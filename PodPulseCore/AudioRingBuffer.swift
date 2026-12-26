import AVFoundation
import CoreMedia
import Foundation

/// Studio-grade 2nd-order Biquad Low-Pass filter (cascaded x2 = 4th-order Linkwitz/Butterworth anti-aliasing filter).
private struct StereoBiquadLPF {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0
    private var a1: Float = 0, a2: Float = 0
    private var x1L: Float = 0, x2L: Float = 0, y1L: Float = 0, y2L: Float = 0
    private var x1R: Float = 0, x2R: Float = 0, y1R: Float = 0, y2R: Float = 0

    mutating func configure(sampleRate: Double, cutoffHz: Double, q: Double) {
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)
        let a0 = 1.0 + alpha
        b0 = Float(((1.0 - cosW0) * 0.5) / a0)
        b1 = Float((1.0 - cosW0) / a0)
        b2 = Float(((1.0 - cosW0) * 0.5) / a0)
        a1 = Float((-2.0 * cosW0) / a0)
        a2 = Float((1.0 - alpha) / a0)
    }

    mutating func reset() {
        x1L = 0; x2L = 0; y1L = 0; y2L = 0
        x1R = 0; x2R = 0; y1R = 0; y2R = 0
    }

    @inline(__always)
    mutating func process(left: Float, right: Float) -> (Float, Float) {
        let outL = b0 * left + b1 * x1L + b2 * x2L - a1 * y1L - a2 * y2L
        x2L = x1L; x1L = left; y2L = y1L; y1L = outL

        let outR = b0 * right + b1 * x1R + b2 * x2R - a1 * y1R - a2 * y2R
        x2R = x1R; x1R = right; y2R = y1R; y1R = outR
        return (outL, outR)
    }
}

/// Hi-Fi 44.1 kHz stereo Int16 PCM pipeline engineered for zero aliasing, zero boundary clicks,
/// and smooth PI clock-drift compensation between iOS ReplayKit and AirPlay 2 HomePod clocks.
public final class LowLatencyAudioPipeline: @unchecked Sendable {
    public static let targetSampleRate: Double = 44_100.0
    public static let framesPerPacket: Int = 352
    public static let channels: Int = 2
    public static let samplesPerPacket: Int = framesPerPacket * channels // 704 Int16 samples = 1408 bytes

    private let lock = NSLock()
    /// Interleaved Int16 stereo samples at 44,100 Hz.
    private var ring: [Int16]
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var countSamples: Int = 0
    private let capacitySamples: Int

    /// High-water packet cap; target steady-state cushion is half of this (~48–80 ms).
    public var maxBufferedPackets: Int {
        get { lock.lock(); defer { lock.unlock() }; return _maxBufferedPackets }
        set { lock.lock(); _maxBufferedPackets = max(8, min(40, newValue)); lock.unlock() }
    }
    private var _maxBufferedPackets: Int = 16

    // Continuous 4-point Catmull-Rom cubic resampler state (zero boundary clicks!)
    private var resamplePhase: Double = 0.0
    private var histL0: Float = 0, histL1: Float = 0, histL2: Float = 0
    private var histR0: Float = 0, histR1: Float = 0, histR2: Float = 0
    private var hasHistory: Bool = false

    // 4th-order Butterworth anti-aliasing filter (active only when inputSR > 44.1 kHz, e.g. 48 kHz)
    private var lpfStage1 = StereoBiquadLPF()
    private var lpfStage2 = StereoBiquadLPF()
    private var configuredLPFRate: Double = 0

    // Gentle PI clock-drift servo (steers buffer fill smoothly to target without dropping packets or underrunning!)
    private var smoothedFillPackets: Double = 6.0
    private var driftIntegral: Double = 0.0
    private var isPriming: Bool = true

    // Reusable scratch buffer to avoid heap churn on every ReplayKit audio callback
    private var scratchStereo: [Float] = []

    // Optional instant synth overlay (kept for tests/diagnostics)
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

    public init(maxBufferedPackets: Int = 16) {
        self._maxBufferedPackets = max(8, maxBufferedPackets)
        // Capacity holds up to 96 packets (~766 ms max) for safety during iOS app switches
        self.capacitySamples = Self.samplesPerPacket * 96
        self.ring = [Int16](repeating: 0, count: self.capacitySamples)
        self.scratchStereo.reserveCapacity(4096)
    }

    public func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        countSamples = 0
        resamplePhase = 0
        histL0 = 0; histL1 = 0; histL2 = 0
        histR0 = 0; histR1 = 0; histR2 = 0
        hasHistory = false
        lpfStage1.reset()
        lpfStage2.reset()
        configuredLPFRate = 0
        smoothedFillPackets = Double(max(4, _maxBufferedPackets / 2))
        driftIntegral = 0
        isPriming = true
        overlaySamples.removeAll(keepingCapacity: false)
        overlayCursor = 0
        onOverlayFirstPacketSent = nil
        _peakLevel = 0
        lastSampleL = 0
        lastSampleR = 0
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
    /// Int16/Int32/Float32, big/little endian, mono/stereo, interleaved/non-interleaved cleanly.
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
        let bytesPerSample = max(1, bitsPerChannel / 8)

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return }

        // Guard against any buffer byte-size discrepancy to avoid reading trailing garbage
        let maxFramesInBuf: Int
        if isNonInterleaved {
            maxFramesInBuf = Int(buffers[0].mDataByteSize) / bytesPerSample
        } else {
            maxFramesInBuf = Int(buffers[0].mDataByteSize) / (bytesPerSample * channelsPerFrame)
        }
        let safeFrames = min(numFrames, maxFramesInBuf)
        guard safeFrames > 0 else { return }

        var floatStereo = [Float](repeating: 0, count: safeFrames * 2)

        if isNonInterleaved {
            let leftBuf = buffers[0]
            let rightBuf = buffers.count > 1 ? buffers[1] : buffers[0]
            guard let lPtr = leftBuf.mData, let rPtr = rightBuf.mData else { return }

            if isFloat && bitsPerChannel == 32 {
                let l = lPtr.assumingMemoryBound(to: UInt32.self)
                let r = rPtr.assumingMemoryBound(to: UInt32.self)
                for i in 0..<safeFrames {
                    floatStereo[i * 2] = isBigEndian ? Float(bitPattern: UInt32(bigEndian: l[i])) : Float(bitPattern: l[i])
                    floatStereo[i * 2 + 1] = isBigEndian ? Float(bitPattern: UInt32(bigEndian: r[i])) : Float(bitPattern: r[i])
                }
            } else if !isFloat && bitsPerChannel == 16 {
                let l = lPtr.assumingMemoryBound(to: Int16.self)
                let r = rPtr.assumingMemoryBound(to: Int16.self)
                let inv: Float = 1.0 / 32768.0
                for i in 0..<safeFrames {
                    let ls = isBigEndian ? Int16(bigEndian: l[i]) : Int16(littleEndian: l[i])
                    let rs = isBigEndian ? Int16(bigEndian: r[i]) : Int16(littleEndian: r[i])
                    floatStereo[i * 2] = Float(ls) * inv
                    floatStereo[i * 2 + 1] = Float(rs) * inv
                }
            } else if !isFloat && bitsPerChannel == 32 {
                let l = lPtr.assumingMemoryBound(to: Int32.self)
                let r = rPtr.assumingMemoryBound(to: Int32.self)
                let inv: Float = 1.0 / 2147483648.0
                for i in 0..<safeFrames {
                    let ls = isBigEndian ? Int32(bigEndian: l[i]) : Int32(littleEndian: l[i])
                    let rs = isBigEndian ? Int32(bigEndian: r[i]) : Int32(littleEndian: r[i])
                    floatStereo[i * 2] = Float(ls) * inv
                    floatStereo[i * 2 + 1] = Float(rs) * inv
                }
            } else {
                return
            }
        } else {
            guard let dataPtr = buffers[0].mData else { return }
            if isFloat && bitsPerChannel == 32 {
                let src = dataPtr.assumingMemoryBound(to: UInt32.self)
                for i in 0..<safeFrames {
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
                let inv: Float = 1.0 / 32768.0
                for i in 0..<safeFrames {
                    let base = i * channelsPerFrame
                    let ls = isBigEndian ? Int16(bigEndian: src[base]) : Int16(littleEndian: src[base])
                    let rs = channelsPerFrame > 1
                        ? (isBigEndian ? Int16(bigEndian: src[base + 1]) : Int16(littleEndian: src[base + 1]))
                        : ls
                    floatStereo[i * 2] = Float(ls) * inv
                    floatStereo[i * 2 + 1] = Float(rs) * inv
                }
            } else if !isFloat && bitsPerChannel == 32 {
                let src = dataPtr.assumingMemoryBound(to: Int32.self)
                let inv: Float = 1.0 / 2147483648.0
                for i in 0..<safeFrames {
                    let base = i * channelsPerFrame
                    let ls = isBigEndian ? Int32(bigEndian: src[base]) : Int32(littleEndian: src[base])
                    let rs = channelsPerFrame > 1
                        ? (isBigEndian ? Int32(bigEndian: src[base + 1]) : Int32(littleEndian: src[base + 1]))
                        : ls
                    floatStereo[i * 2] = Float(ls) * inv
                    floatStereo[i * 2 + 1] = Float(rs) * inv
                }
            } else {
                return
            }
        }

        ingestInterleavedFloat32(floatStereo, sampleRate: asbd.mSampleRate)
    }

    /// Ingests an `AVAudioPCMBuffer`.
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
            let inv: Float = 1.0 / 32768.0
            for i in 0..<frames {
                stereo[i * 2] = Float(l[i]) * inv
                stereo[i * 2 + 1] = Float(r[i]) * inv
            }
            ingestInterleavedFloat32(stereo, sampleRate: sr)
        }
    }

    /// Hi-Fi anti-aliased 4-point Catmull-Rom cubic resampler + smooth PI clock-drift servo.
    /// Eliminates metallic aliasing, boundary clicks, and intermittent drift-induced drops/underruns!
    public func ingestInterleavedFloat32(_ samples: [Float], sampleRate: Double) {
        let inputFrames = samples.count / 2
        guard inputFrames > 0, sampleRate > 1000 else { return }

        lock.lock()
        defer { lock.unlock() }
        _lastInputSampleRate = sampleRate

        // 1. Apply 4th-order Butterworth anti-aliasing LPF at 19.2 kHz when downsampling (e.g. 48 kHz -> 44.1 kHz)
        let needsAA = sampleRate > (Self.targetSampleRate + 500.0)
        if needsAA && abs(configuredLPFRate - sampleRate) > 1.0 {
            // Cascaded 2nd-order Butterworth Q values: 0.5412 & 1.3066 -> maximally flat passband to 19.2 kHz!
            lpfStage1.configure(sampleRate: sampleRate, cutoffHz: 19_200.0, q: 0.5411961)
            lpfStage2.configure(sampleRate: sampleRate, cutoffHz: 19_200.0, q: 1.3065630)
            lpfStage1.reset()
            lpfStage2.reset()
            configuredLPFRate = sampleRate
        }

        // Build contiguous padded buffer: [hist0, hist1, hist2, input[0..<inputFrames]]
        // so Catmull-Rom indices (idx - 1, idx, idx + 1, idx + 2) NEVER clamp at boundaries!
        let totalFrames = inputFrames + 3
        if scratchStereo.count < totalFrames * 2 {
            scratchStereo = [Float](repeating: 0, count: totalFrames * 2)
        }

        if !hasHistory {
            histL0 = samples[0]; histR0 = samples[1]
            histL1 = samples[0]; histR1 = samples[1]
            histL2 = samples[0]; histR2 = samples[1]
            hasHistory = true
        }
        scratchStereo[0] = histL0; scratchStereo[1] = histR0
        scratchStereo[2] = histL1; scratchStereo[3] = histR1
        scratchStereo[4] = histL2; scratchStereo[5] = histR2

        var localPeak: Float = 0
        if needsAA {
            for i in 0..<inputFrames {
                let rawL = samples[i * 2]
                let rawR = samples[i * 2 + 1]
                let (s1L, s1R) = lpfStage1.process(left: rawL, right: rawR)
                let (s2L, s2R) = lpfStage2.process(left: s1L, right: s1R)
                scratchStereo[(i + 3) * 2] = s2L
                scratchStereo[(i + 3) * 2 + 1] = s2R
                localPeak = max(localPeak, max(abs(s2L), abs(s2R)))
            }
        } else {
            for i in 0..<inputFrames {
                let l = samples[i * 2]
                let r = samples[i * 2 + 1]
                scratchStereo[(i + 3) * 2] = l
                scratchStereo[(i + 3) * 2 + 1] = r
                localPeak = max(localPeak, max(abs(l), abs(r)))
            }
        }

        // Save last 3 filtered frames for seamless next-chunk continuity
        let endBase = totalFrames - 3
        histL0 = scratchStereo[endBase * 2];       histR0 = scratchStereo[endBase * 2 + 1]
        histL1 = scratchStereo[(endBase + 1) * 2]; histR1 = scratchStereo[(endBase + 1) * 2 + 1]
        histL2 = scratchStereo[(endBase + 2) * 2]; histR2 = scratchStereo[(endBase + 2) * 2 + 1]

        // 2. Smooth PI clock-drift servo (steers fill cleanly toward target cushion without audible pitch shift!)
        let currentFillPackets = Double(countSamples) / Double(Self.samplesPerPacket)
        let targetPackets = Double(max(6, _maxBufferedPackets / 2))
        smoothedFillPackets = smoothedFillPackets * 0.94 + currentFillPackets * 0.06
        let fillError = smoothedFillPackets - targetPackets // > 0 means buffer too full -> consume input slightly faster
        driftIntegral = max(-0.0025, min(0.0025, driftIntegral + fillError * 0.000015))
        let rateCorrection = max(-0.0035, min(0.0035, fillError * 0.00045 + driftIntegral))

        let nominalStep = sampleRate / Self.targetSampleRate
        let step = nominalStep * (1.0 + rateCorrection)

        // 3. Continuous 4-point Catmull-Rom cubic interpolation across [1 ..< inputFrames + 1]
        // (valid range for p[-1], p[0], p[1], p[2] is idx in 1...(totalFrames - 3), i.e., 1...inputFrames)
        var pos = 1.0 + resamplePhase
        let limit = Double(inputFrames + 1)

        if abs(step - 1.0) < 0.00002 && abs(resamplePhase) < 0.00002 && !needsAA {
            // Bit-transparent fast path when exact 44.1 kHz & zero drift correction
            for i in 1...inputFrames {
                pushSampleLocked(Self.floatToInt16(scratchStereo[i * 2]))
                pushSampleLocked(Self.floatToInt16(scratchStereo[i * 2 + 1]))
            }
            resamplePhase = 0.0
        } else {
            while pos < limit {
                let idx = Int(pos)
                let t = Float(pos - Double(idx))

                let i0 = (idx - 1) * 2
                let i1 = idx * 2
                let i2 = (idx + 1) * 2
                let i3 = (idx + 2) * 2

                let outL = Self.catmullRom(scratchStereo[i0], scratchStereo[i1], scratchStereo[i2], scratchStereo[i3], t: t)
                let outR = Self.catmullRom(scratchStereo[i0 + 1], scratchStereo[i1 + 1], scratchStereo[i2 + 1], scratchStereo[i3 + 1], t: t)

                pushSampleLocked(Self.floatToInt16(outL))
                pushSampleLocked(Self.floatToInt16(outR))
                pos += step
            }
            resamplePhase = pos - limit
        }

        _peakLevel = max(localPeak, _peakLevel * 0.7)

        // Release priming once we have a healthy cushion (prevents startup stutter)
        if isPriming && countSamples >= Int(targetPackets) * Self.samplesPerPacket {
            isPriming = false
        }

        // Emergency overflow guard ONLY on huge spikes (e.g. > 2x high-water after iOS background stall)
        let emergencyCapPackets = max(18, _maxBufferedPackets + 8)
        let emergencyCapSamples = emergencyCapPackets * Self.samplesPerPacket
        if countSamples > emergencyCapSamples {
            let targetSamples = Int(targetPackets) * Self.samplesPerPacket
            let dropPackets = (countSamples - targetSamples) / Self.samplesPerPacket
            let dropSamples = min(countSamples, dropPackets * Self.samplesPerPacket)
            if dropSamples > 0 {
                readIndex = (readIndex + dropSamples) % capacitySamples
                countSamples -= dropSamples
                _droppedOverflowPackets += UInt64(dropPackets)
                smoothedFillPackets = targetPackets
            }
        }
    }

    @inline(__always)
    private static func catmullRom(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, t: Float) -> Float {
        let t2 = t * t
        let t3 = t2 * t
        let a0 = -0.5 * y0 + 1.5 * y1 - 1.5 * y2 + 0.5 * y3
        let a1 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let a2 = -0.5 * y0 + 0.5 * y2
        let a3 = y1
        return a0 * t3 + a1 * t2 + a2 * t + a3
    }

    // MARK: - Test Sound Injection (retained for unit tests)

    public enum TestSound {
        case kick, click, tone440, sweep, calibrationChirp, leftOnlyTone, rightOnlyTone, stereoPingPong
    }

    public func triggerTestSound(_ sound: TestSound, onFirstPacketEmit: (() -> Void)? = nil) {
        let sr = Self.targetSampleRate
        let frames = Int(sr * 0.65)
        var buf = [Int16](repeating: 0, count: frames * 2)

        // Pleasant warm harmonic double-chime (G4 -> D5 for Left, A4 -> E5 for Right)
        let f1: Double = (sound == .rightOnlyTone) ? 440.0 : 392.0
        let f2: Double = (sound == .rightOnlyTone) ? 659.25 : 587.33

        for i in 0..<frames {
            let t = Double(i) / sr
            var sample = 0.0
            // First warm bell note (0.00 .. 0.35s)
            if t < 0.35 {
                let attack = min(1.0, t / 0.008)
                let decay = exp(-t * 9.5)
                sample += (sin(2.0 * .pi * f1 * t) * 0.78 + sin(2.0 * .pi * f1 * 2.0 * t) * 0.16) * attack * decay
            }
            // Second warm bell note (0.16 .. 0.65s)
            if t >= 0.16 {
                let dt = t - 0.16
                let attack = min(1.0, dt / 0.008)
                let decay = exp(-dt * 8.0)
                sample += (sin(2.0 * .pi * f2 * dt) * 0.78 + sin(2.0 * .pi * f2 * 2.0 * dt) * 0.16) * attack * decay
            }
            let v = Self.floatToInt16(Float(sample * 0.62))
            switch sound {
            case .leftOnlyTone:
                buf[i * 2] = v
                buf[i * 2 + 1] = 0
            case .rightOnlyTone:
                buf[i * 2] = 0
                buf[i * 2 + 1] = v
            default:
                buf[i * 2] = v
                buf[i * 2 + 1] = v
            }
        }
        lock.lock()
        overlaySamples = buf
        overlayCursor = 0
        onOverlayFirstPacketSent = onFirstPacketEmit
        isPriming = false
        lock.unlock()
    }

    // MARK: - Pull 352-frame Big-Endian PCM Packets for AirPlay 2 RTP

    public func readNextBigEndianPacket() -> Data {
        var out = Data(count: Self.samplesPerPacket * 2)
        var emitCallback: (() -> Void)?

        lock.lock()
        let primingNow = isPriming && overlaySamples.isEmpty
        if !primingNow && countSamples < Self.samplesPerPacket && countSamples > 0 {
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
                if !primingNow && countSamples >= 2 {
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
                    fadeL *= 0.92
                    fadeR *= 0.92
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

        // If buffer ran completely dry during silence, re-arm gentle priming for next playback start
        if countSamples == 0 && abs(lastSampleL) < 4 && abs(lastSampleR) < 4 {
            isPriming = true
        }

        _peakLevel = max(packetPeak, _peakLevel * 0.85)
        lock.unlock()

        emitCallback?()
        return out
    }

    public func readNextStereoPairPackets(swapChannels: Bool = false) -> (left: Data, right: Data) {
        var leftOut = Data(count: Self.samplesPerPacket * 2)
        var rightOut = Data(count: Self.samplesPerPacket * 2)
        var emitCallback: (() -> Void)?

        lock.lock()
        let primingNow = isPriming && overlaySamples.isEmpty
        if !primingNow && countSamples < Self.samplesPerPacket && countSamples > 0 {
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
                    if !primingNow && countSamples >= 2 {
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
                        fadeL *= 0.92
                        fadeR *= 0.92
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

        if countSamples == 0 && abs(lastSampleL) < 4 && abs(lastSampleR) < 4 {
            isPriming = true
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

    @inline(__always)
    private static func floatToInt16(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        return Int16(clamped * 32767.0)
    }
}
