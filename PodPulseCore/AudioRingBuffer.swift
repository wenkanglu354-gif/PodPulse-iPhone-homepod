import AVFoundation
import CoreMedia
import Foundation

/// Low-latency 44.1 kHz stereo Int16 PCM feed with bounded queue depth (prevents latency creep),
/// built-in linear resampler (handles 48 kHz ReplayKit audio -> 44.1 kHz), and instant zero-latency synth/chirp injector.
public final class LowLatencyAudioPipeline: @unchecked Sendable {
    public static let targetSampleRate: Double = 44_100.0
    public static let framesPerPacket: Int = 352
    public static let channels: Int = 2
    public static let samplesPerPacket: Int = framesPerPacket * channels // 704 Int16 samples = 1408 bytes

    private let lock = NSLock()
    /// Interleaved Int16 stereo samples at 44,100 Hz waiting to be packetized.
    private var ring: [Int16]
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var countSamples: Int = 0
    private let capacitySamples: Int

    /// Maximum queued packets before oldest samples are dropped to keep latency tight.
    public var maxBufferedPackets: Int {
        get { lock.lock(); defer { lock.unlock() }; return _maxBufferedPackets }
        set { lock.lock(); _maxBufferedPackets = max(2, min(32, newValue)); lock.unlock() }
    }
    private var _maxBufferedPackets: Int = 5

    // Resampler state for arbitrary input rates (e.g. ReplayKit 48 kHz -> 44.1 kHz)
    private var resamplePhase: Double = 0.0
    private var prevL: Float = 0
    private var prevR: Float = 0

    // Instant synth overlay buffer (for tap pads & acoustic calibration pulses)
    private var overlaySamples: [Int16] = []
    private var overlayCursor: Int = 0
    private var onOverlayFirstPacketSent: (() -> Void)?

    // Live metrics
    private var _droppedOverflowPackets: UInt64 = 0
    private var _underrunPackets: UInt64 = 0
    private var _lastInputSampleRate: Double = 44_100
    private var _peakLevel: Float = 0
    private var lastSampleL: Int16 = 0
    private var lastSampleR: Int16 = 0

    public init(maxBufferedPackets: Int = 12) {
        self._maxBufferedPackets = max(6, maxBufferedPackets)
        // Capacity holds up to 64 packets (~510 ms max), while hysteresis cap keeps latency tight without false drops
        self.capacitySamples = Self.samplesPerPacket * 64
        self.ring = [Int16](repeating: 0, count: self.capacitySamples)
    }

    public func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        countSamples = 0
        resamplePhase = 0
        prevL = 0
        prevR = 0
        overlaySamples.removeAll(keepingCapacity: false)
        overlayCursor = 0
        onOverlayFirstPacketSent = nil
        _peakLevel = 0
        lock.unlock()
    }

    public var metrics: (bufferedPackets: Int, droppedOverflow: UInt64, underruns: UInt64, inputRate: Double, level: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (
            countSamples / Self.samplesPerPacket,
            _droppedOverflowPackets,
            _underrunPackets,
            _lastInputSampleRate,
            _peakLevel
        )
    }

    // MARK: - Ingest from ReplayKit CMSampleBuffer

    /// Ingests any PCM `CMSampleBuffer` (ReplayKit `.audioApp` / `.audioMic`), handling 44.1k/48k,
    /// Int16/Float32, big/little endian, mono/stereo, interleaved/non-interleaved cleanly.
    public func ingest(sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferListSizeNeeded: Int = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSizeNeeded > 0 else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channelsPerFrame = max(1, Int(asbd.mChannelsPerFrame))
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return }

        var floatStereo = [Float](repeating: 0, count: numFrames * 2)

        if isNonInterleaved {
            let leftBuf = buffers[0]
            let rightBuf = buffers.count > 1 ? buffers[1] : buffers[0]
            guard let lPtr = leftBuf.mData, let rPtr = rightBuf.mData else { return }

            if isFloat && bitsPerChannel == 32 {
                let l = lPtr.assumingMemoryBound(to: UInt32.self)
                let r = rPtr.assumingMemoryBound(to: UInt32.self)
                for i in 0..<numFrames {
                    let lv = isBigEndian ? Float(bitPattern: UInt32(bigEndian: l[i])) : Float(bitPattern: l[i])
                    let rv = isBigEndian ? Float(bitPattern: UInt32(bigEndian: r[i])) : Float(bitPattern: r[i])
                    floatStereo[i * 2] = lv
                    floatStereo[i * 2 + 1] = rv
                }
            } else if !isFloat && bitsPerChannel == 16 {
                let l = lPtr.assumingMemoryBound(to: Int16.self)
                let r = rPtr.assumingMemoryBound(to: Int16.self)
                for i in 0..<numFrames {
                    let ls = isBigEndian ? Int16(bigEndian: l[i]) : Int16(littleEndian: l[i])
                    let rs = isBigEndian ? Int16(bigEndian: r[i]) : Int16(littleEndian: r[i])
                    floatStereo[i * 2] = Float(ls) / 32768.0
                    floatStereo[i * 2 + 1] = Float(rs) / 32768.0
                }
            } else {
                return
            }
        } else {
            guard let dataPtr = buffers[0].mData else { return }
            if isFloat && bitsPerChannel == 32 {
                let src = dataPtr.assumingMemoryBound(to: UInt32.self)
                for i in 0..<numFrames {
                    let base = i * channelsPerFrame
                    let lv = isBigEndian ? Float(bitPattern: UInt32(bigEndian: src[base])) : Float(bitPattern: src[base])
                    let rv = channelsPerFrame > 1
                        ? (isBigEndian ? Float(bitPattern: UInt32(bigEndian: src[base + 1])) : Float(bitPattern: src[base + 1]))
                        : lv
                    floatStereo[i * 2] = lv
                    floatStereo[i * 2 + 1] = rv
                }
            } else if !isFloat && bitsPerChannel == 16 {
                let src = dataPtr.assumingMemoryBound(to: Int16.self)
                for i in 0..<numFrames {
                    let base = i * channelsPerFrame
                    let ls = isBigEndian ? Int16(bigEndian: src[base]) : Int16(littleEndian: src[base])
                    let rs = channelsPerFrame > 1
                        ? (isBigEndian ? Int16(bigEndian: src[base + 1]) : Int16(littleEndian: src[base + 1]))
                        : ls
                    floatStereo[i * 2] = Float(ls) / 32768.0
                    floatStereo[i * 2 + 1] = Float(rs) / 32768.0
                }
            } else {
                return
            }
        }

        ingestInterleavedFloat32(floatStereo, sampleRate: asbd.mSampleRate)
    }

    /// Ingests an `AVAudioPCMBuffer` (from local file playback or live microphone capture).
    public func ingest(pcmBuffer: AVAudioPCMBuffer) {
        let frames = Int(pcmBuffer.frameLength)
        guard frames > 0 else { return }
        let sr = pcmBuffer.format.sampleRate
        let ch = Int(pcmBuffer.format.channelCount)
        var stereo = [Float](repeating: 0, count: frames * 2)

        if let floatChannels = pcmBuffer.floatChannelData {
            let l = floatChannels[0]
            let r = ch > 1 ? floatChannels[1] : floatChannels[0]
            for i in 0..<frames {
                stereo[i * 2] = l[i]
                stereo[i * 2 + 1] = r[i]
            }
            ingestInterleavedFloat32(stereo, sampleRate: sr)
        } else if let int16Channels = pcmBuffer.int16ChannelData {
            let l = int16Channels[0]
            let r = ch > 1 ? int16Channels[1] : int16Channels[0]
            for i in 0..<frames {
                stereo[i * 2] = Float(l[i]) / 32768.0
                stereo[i * 2 + 1] = Float(r[i]) / 32768.0
            }
            ingestInterleavedFloat32(stereo, sampleRate: sr)
        }
    }

    /// Resamples interleaved stereo Float32 at `sampleRate` to 44,100 Hz Int16 and pushes into the bounded ring.
    public func ingestInterleavedFloat32(_ samples: [Float], sampleRate: Double) {
        let inputFrames = samples.count / 2
        guard inputFrames > 0, sampleRate > 1000 else { return }

        lock.lock()
        defer { lock.unlock() }
        _lastInputSampleRate = sampleRate

        var localPeak: Float = 0

        if abs(sampleRate - Self.targetSampleRate) < 1.0 {
            for i in 0..<inputFrames {
                let l = samples[i * 2]
                let r = samples[i * 2 + 1]
                localPeak = max(localPeak, max(abs(l), abs(r)))
                pushSampleLocked(Self.floatToInt16(l))
                pushSampleLocked(Self.floatToInt16(r))
            }
        } else {
            let step = sampleRate / Self.targetSampleRate
            var pos = resamplePhase
            while pos < Double(inputFrames) {
                let idx = Int(floor(pos))
                let frac = Float(pos - Double(idx))
                let l0 = idx < 0 ? prevL : samples[idx * 2]
                let r0 = idx < 0 ? prevR : samples[idx * 2 + 1]
                let nextIdx = min(idx + 1, inputFrames - 1)
                let l1 = samples[nextIdx * 2]
                let r1 = samples[nextIdx * 2 + 1]
                let l = l0 + (l1 - l0) * frac
                let r = r0 + (r1 - r0) * frac
                localPeak = max(localPeak, max(abs(l), abs(r)))
                pushSampleLocked(Self.floatToInt16(l))
                pushSampleLocked(Self.floatToInt16(r))
                pos += step
            }
            resamplePhase = pos - Double(inputFrames)
            prevL = samples[(inputFrames - 1) * 2]
            prevR = samples[(inputFrames - 1) * 2 + 1]
        }

        _peakLevel = max(localPeak, _peakLevel * 0.7)

        // Hysteresis overflow guard: ReplayKit delivers irregular 20-46ms bursts (~3-6 packets at once).
        // Only trim when exceeding high-water mark, and trim gently down to target cushion (5 packets = ~40ms)
        // so normal ReplayKit bursts NEVER cause alternating overflow-drop / underrun stutter!
        let highWaterPackets = max(8, _maxBufferedPackets)
        let targetPackets = max(4, highWaterPackets / 2)
        let highWaterSamples = highWaterPackets * Self.samplesPerPacket
        if countSamples > highWaterSamples {
            let targetSamples = targetPackets * Self.samplesPerPacket
            let excess = countSamples - targetSamples
            let dropPackets = excess / Self.samplesPerPacket
            let dropSamples = min(countSamples, dropPackets * Self.samplesPerPacket)
            if dropSamples > 0 {
                readIndex = (readIndex + dropSamples) % capacitySamples
                countSamples -= dropSamples
                _droppedOverflowPackets += UInt64(dropPackets)
            }
        }
    }

    // MARK: - Zero-Latency Synth & Acoustic Test Pulse Injection

    public enum TestSound {
        case kick
        case click
        case tone440
        case sweep
        case calibrationChirp
        case leftOnlyTone
        case rightOnlyTone
        case stereoPingPong
    }

    /// Injects a synthesized test sound directly at the head of the next outgoing RTP packet (zero queue latency!).
    public func triggerTestSound(_ sound: TestSound, onFirstPacketEmit: (() -> Void)? = nil) {
        let sr = Self.targetSampleRate
        let samples: [Int16]

        switch sound {
        case .kick:
            let frames = Int(sr * 0.22)
            var buf = [Int16](repeating: 0, count: frames * 2)
            var phase = 0.0
            for i in 0..<frames {
                let t = Double(i) / sr
                let freq = 48.0 + 130.0 * exp(-t * 28.0)
                let env = exp(-t * 14.0)
                phase += 2.0 * .pi * freq / sr
                let v = Self.floatToInt16(Float(sin(phase) * env * 0.85))
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
            samples = buf

        case .click:
            let frames = Int(sr * 0.045)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                let env = exp(-t * 110.0)
                let wave = sin(2.0 * .pi * 1800.0 * t) * 0.7 + sin(2.0 * .pi * 3600.0 * t) * 0.3
                let v = Self.floatToInt16(Float(wave * env * 0.9))
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
            samples = buf

        case .tone440:
            let frames = Int(sr * 0.45)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                let attack = min(1.0, t / 0.01)
                let release = min(1.0, (0.45 - t) / 0.04)
                let env = max(0.0, min(attack, release))
                let v = Self.floatToInt16(Float(sin(2.0 * .pi * 440.0 * t) * env * 0.55))
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
            samples = buf

        case .sweep:
            let frames = Int(sr * 0.50)
            var buf = [Int16](repeating: 0, count: frames * 2)
            var phase = 0.0
            for i in 0..<frames {
                let t = Double(i) / sr
                let freq = 220.0 * pow(8.0, t / 0.50)
                phase += 2.0 * .pi * freq / sr
                let env = min(1.0, t / 0.01) * min(1.0, (0.50 - t) / 0.03)
                let v = Self.floatToInt16(Float(sin(phase) * env * 0.5))
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
            samples = buf

        case .calibrationChirp:
            // Ultra-sharp 20 ms 2.4 kHz tone burst for accurate acoustic microphone peak detection
            let frames = Int(sr * 0.020)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                let window = sin(.pi * Double(i) / Double(frames))
                let wave = sin(2.0 * .pi * 2400.0 * t)
                let v = Self.floatToInt16(Float(wave * window * 0.95))
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
            samples = buf

        case .leftOnlyTone:
            let frames = Int(sr * 0.45)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                let env = max(0.0, min(min(1.0, t / 0.01), min(1.0, (0.45 - t) / 0.04)))
                let v = Self.floatToInt16(Float(sin(2.0 * .pi * 392.0 * t) * env * 0.65))
                buf[i * 2] = v      // Left only
                buf[i * 2 + 1] = 0
            }
            samples = buf

        case .rightOnlyTone:
            let frames = Int(sr * 0.45)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                let env = max(0.0, min(min(1.0, t / 0.01), min(1.0, (0.45 - t) / 0.04)))
                let v = Self.floatToInt16(Float(sin(2.0 * .pi * 523.25 * t) * env * 0.65))
                buf[i * 2] = 0
                buf[i * 2 + 1] = v  // Right only
            }
            samples = buf

        case .stereoPingPong:
            // 0.35s Left (392 Hz) -> 0.10s gap -> 0.35s Right (523 Hz) -> 0.35s Both chord!
            let frames = Int(sr * 1.15)
            var buf = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let t = Double(i) / sr
                if t < 0.35 {
                    let env = max(0.0, min(min(1.0, t / 0.01), min(1.0, (0.35 - t) / 0.04)))
                    buf[i * 2] = Self.floatToInt16(Float(sin(2.0 * .pi * 392.0 * t) * env * 0.65))
                } else if t >= 0.45 && t < 0.80 {
                    let dt = t - 0.45
                    let env = max(0.0, min(min(1.0, dt / 0.01), min(1.0, (0.35 - dt) / 0.04)))
                    buf[i * 2 + 1] = Self.floatToInt16(Float(sin(2.0 * .pi * 523.25 * dt) * env * 0.65))
                } else if t >= 0.85 {
                    let dt = t - 0.85
                    let env = max(0.0, min(min(1.0, dt / 0.01), min(1.0, (0.30 - dt) / 0.05)))
                    let vl = Self.floatToInt16(Float(sin(2.0 * .pi * 392.0 * dt) * env * 0.55))
                    let vr = Self.floatToInt16(Float(sin(2.0 * .pi * 523.25 * dt) * env * 0.55))
                    buf[i * 2] = vl
                    buf[i * 2 + 1] = vr
                }
            }
            samples = buf
        }

        lock.lock()
        overlaySamples = samples
        overlayCursor = 0
        onOverlayFirstPacketSent = onFirstPacketEmit
        lock.unlock()
    }

    // MARK: - Pull 352-frame Big-Endian PCM Packet for AirPlay 2 RTP

    /// Produces a 1408-byte big-endian 16-bit stereo PCM payload (352 frames @ 44.1 kHz).
    public func readNextBigEndianPacket() -> Data {
        var out = Data(count: Self.samplesPerPacket * 2)
        var emitCallback: (() -> Void)?

        lock.lock()
        let hasRingPacket = countSamples >= Self.samplesPerPacket
        if !hasRingPacket && countSamples > 0 {
            _underrunPackets += 1
        }
        if overlayCursor == 0 && !overlaySamples.isEmpty {
            emitCallback = onOverlayFirstPacketSent
            onOverlayFirstPacketSent = nil
        }

        var packetPeak: Float = 0

        out.withUnsafeMutableBytes { rawBuf in
            let dst = rawBuf.bindMemory(to: UInt8.self)
            var fadeL = Float(lastSampleL)
            var fadeR = Float(lastSampleR)
            for frame in 0..<Self.framesPerPacket {
                var sL: Int32 = 0
                var sR: Int32 = 0
                if countSamples >= 2 {
                    let lVal = ring[readIndex]
                    readIndex = (readIndex + 1) % capacitySamples
                    let rVal = ring[readIndex]
                    readIndex = (readIndex + 1) % capacitySamples
                    countSamples -= 2
                    sL = Int32(lVal)
                    sR = Int32(rVal)
                    fadeL = Float(lVal)
                    fadeR = Float(rVal)
                } else {
                    // Smooth exponential decay on underrun instead of hard-clipping to 0 (prevents clicks/pops)
                    fadeL *= 0.88
                    fadeR *= 0.88
                    sL = Int32(fadeL)
                    sR = Int32(fadeR)
                }

                if overlayCursor + 1 < overlaySamples.count {
                    sL += Int32(overlaySamples[overlayCursor])
                    sR += Int32(overlaySamples[overlayCursor + 1])
                    overlayCursor += 2
                }

                let clampedL = Int16(max(Int32(Int16.min), min(Int32(Int16.max), sL)))
                let clampedR = Int16(max(Int32(Int16.min), min(Int32(Int16.max), sR)))
                lastSampleL = clampedL
                lastSampleR = clampedR

                let absNorm = max(abs(Float(clampedL)), abs(Float(clampedR))) / 32768.0
                if absNorm > packetPeak { packetPeak = absNorm }

                // AirPlay 2 raw PCM (ct=1, audioFormat=0x800) requires BIG-ENDIAN signed 16-bit samples!
                let uL = UInt16(bitPattern: clampedL)
                let uR = UInt16(bitPattern: clampedR)
                let byteBase = frame * 4
                dst[byteBase] = UInt8(uL >> 8)
                dst[byteBase + 1] = UInt8(uL & 0xFF)
                dst[byteBase + 2] = UInt8(uR >> 8)
                dst[byteBase + 3] = UInt8(uR & 0xFF)
            }
        }

        if overlayCursor >= overlaySamples.count && !overlaySamples.isEmpty {
            overlaySamples.removeAll(keepingCapacity: false)
            overlayCursor = 0
        }

        _peakLevel = max(packetPeak, _peakLevel * 0.85)
        lock.unlock()

        emitCallback?()
        return out
    }

    /// Produces synchronized Left (`[L, L]`) and Right (`[R, R]`) 1408-byte big-endian PCM packets
    /// from the same 352 stereo frames for HomePod 2 Stereo Pair streaming (full 0 dB per channel, zero ring contention!).
    public func readNextStereoPairPackets(swapChannels: Bool = false) -> (left: Data, right: Data) {
        var leftOut = Data(count: Self.samplesPerPacket * 2)
        var rightOut = Data(count: Self.samplesPerPacket * 2)
        var emitCallback: (() -> Void)?

        lock.lock()
        let hasRingPacket = countSamples >= Self.samplesPerPacket
        if !hasRingPacket && countSamples > 0 {
            _underrunPackets += 1
        }
        if overlayCursor == 0 && !overlaySamples.isEmpty {
            emitCallback = onOverlayFirstPacketSent
            onOverlayFirstPacketSent = nil
        }

        var packetPeak: Float = 0

        leftOut.withUnsafeMutableBytes { lRaw in
            rightOut.withUnsafeMutableBytes { rRaw in
                let dstL = lRaw.bindMemory(to: UInt8.self)
                let dstR = rRaw.bindMemory(to: UInt8.self)
                var fadeL = Float(lastSampleL)
                var fadeR = Float(lastSampleR)

                for frame in 0..<Self.framesPerPacket {
                    var sL: Int32 = 0
                    var sR: Int32 = 0
                    if countSamples >= 2 {
                        let lVal = ring[readIndex]
                        readIndex = (readIndex + 1) % capacitySamples
                        let rVal = ring[readIndex]
                        readIndex = (readIndex + 1) % capacitySamples
                        countSamples -= 2
                        sL = Int32(lVal)
                        sR = Int32(rVal)
                        fadeL = Float(lVal)
                        fadeR = Float(rVal)
                    } else {
                        fadeL *= 0.88
                        fadeR *= 0.88
                        sL = Int32(fadeL)
                        sR = Int32(fadeR)
                    }

                    if overlayCursor + 1 < overlaySamples.count {
                        sL += Int32(overlaySamples[overlayCursor])
                        sR += Int32(overlaySamples[overlayCursor + 1])
                        overlayCursor += 2
                    }

                    let clampedL = Int16(max(Int32(Int16.min), min(Int32(Int16.max), sL)))
                    let clampedR = Int16(max(Int32(Int16.min), min(Int32(Int16.max), sR)))
                    lastSampleL = clampedL
                    lastSampleR = clampedR

                    let absNorm = max(abs(Float(clampedL)), abs(Float(clampedR))) / 32768.0
                    if absNorm > packetPeak { packetPeak = absNorm }

                    let chL = UInt16(bitPattern: swapChannels ? clampedR : clampedL)
                    let chR = UInt16(bitPattern: swapChannels ? clampedL : clampedR)
                    let hiL = UInt8(chL >> 8), loL = UInt8(chL & 0xFF)
                    let hiR = UInt8(chR >> 8), loR = UInt8(chR & 0xFF)

                    let byteBase = frame * 4
                    // Send [L, L] to Left HomePod 2 and [R, R] to Right HomePod 2 for full 0 dB loudness!
                    dstL[byteBase] = hiL; dstL[byteBase + 1] = loL
                    dstL[byteBase + 2] = hiL; dstL[byteBase + 3] = loL

                    dstR[byteBase] = hiR; dstR[byteBase + 1] = loR
                    dstR[byteBase + 2] = hiR; dstR[byteBase + 3] = loR
                }
            }
        }

        if overlayCursor >= overlaySamples.count && !overlaySamples.isEmpty {
            overlaySamples.removeAll(keepingCapacity: false)
            overlayCursor = 0
        }

        _peakLevel = max(packetPeak, _peakLevel * 0.85)
        lock.unlock()

        emitCallback?()
        return (leftOut, rightOut)
    }

    private func pushSampleLocked(_ sample: Int16) {
        if countSamples >= capacitySamples {
            readIndex = (readIndex + 1) % capacitySamples
            countSamples -= 1
        }
        ring[writeIndex] = sample
        writeIndex = (writeIndex + 1) % capacitySamples
        countSamples += 1
    }

    private static func floatToInt16(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        return Int16(clamped * 32767.0)
    }
}
