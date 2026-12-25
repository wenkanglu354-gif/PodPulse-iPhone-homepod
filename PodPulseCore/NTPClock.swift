import Darwin
import Foundation

/// Exact monotonic clock mapper matching AirPlay 2 / RAOP timing specifications.
/// Guarantees zero rounding drift between audio packet RTP timestamps (`rtp0 + idx * 352`)
/// and control Sync packets (`rtp_ts(now)` paired with `ntp_at(now)`).
public final class MonotonicNTPClock: Sendable {
    private static let unixToNtpSeconds: UInt64 = 0x83AA_7E80

    public let baseMonotonicNanos: UInt64
    public let baseNTPSeconds: UInt32
    public let baseNTPFraction: UInt32
    public let rtpBase: UInt32
    public let sampleRate: UInt64

    public init(sampleRate: UInt64 = 44_100) {
        self.sampleRate = sampleRate
        self.baseMonotonicNanos = Self.monotonicNanoseconds()

        var rt = timespec()
        clock_gettime(CLOCK_REALTIME, &rt)
        let secs = UInt64(rt.tv_sec) &+ Self.unixToNtpSeconds
        let frac = (UInt64(rt.tv_nsec) << 32) / 1_000_000_000
        self.baseNTPSeconds = UInt32(truncatingIfNeeded: secs)
        self.baseNTPFraction = UInt32(truncatingIfNeeded: frac)
        self.rtpBase = UInt32.random(in: 1_000_000...UInt32.max - 1_000_000)
    }

    public static func monotonicNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    public func nowNTP() -> UInt64 {
        ntp(atMonotonicNanos: Self.monotonicNanoseconds())
    }

    /// Exact 64-bit NTP timestamp (32.32 fixed-point, 1900 epoch) at `monoNs`.
    public func ntp(atMonotonicNanos monoNs: UInt64) -> UInt64 {
        if monoNs >= baseMonotonicNanos {
            let delta = monoNs - baseMonotonicNanos
            let addSecs = delta / 1_000_000_000
            let addNanos = delta % 1_000_000_000
            let addFrac = (addNanos << 32) / 1_000_000_000
            let totalFrac = UInt64(baseNTPFraction) + addFrac
            let carry = UInt32(truncatingIfNeeded: totalFrac >> 32)
            let secs = baseNTPSeconds &+ UInt32(truncatingIfNeeded: addSecs) &+ carry
            let frac = UInt32(truncatingIfNeeded: totalFrac)
            return (UInt64(secs) << 32) | UInt64(frac)
        } else {
            let delta = baseMonotonicNanos - monoNs
            let subSecs = delta / 1_000_000_000
            let subNanos = delta % 1_000_000_000
            let subFrac = (subNanos << 32) / 1_000_000_000
            let (frac, borrow): (UInt32, UInt32)
            if UInt64(baseNTPFraction) >= subFrac {
                frac = UInt32(truncatingIfNeeded: UInt64(baseNTPFraction) - subFrac)
                borrow = 0
            } else {
                frac = UInt32(truncatingIfNeeded: UInt64(baseNTPFraction) + (1 << 32) - subFrac)
                borrow = 1
            }
            let secs = baseNTPSeconds &- UInt32(truncatingIfNeeded: subSecs) &- borrow
            return (UInt64(secs) << 32) | UInt64(frac)
        }
    }

    /// Exact 32-bit RTP timestamp at `monoNs`: `rtpBase + (monoNs - baseMono) * sampleRate`.
    public func rtpTimestamp(atMonotonicNanos monoNs: UInt64) -> UInt32 {
        if monoNs >= baseMonotonicNanos {
            let frames = Self.nanosToFrames(monoNs - baseMonotonicNanos, sampleRate: sampleRate)
            return rtpBase &+ UInt32(truncatingIfNeeded: frames)
        } else {
            let frames = Self.nanosToFrames(baseMonotonicNanos - monoNs, sampleRate: sampleRate)
            return rtpBase &- UInt32(truncatingIfNeeded: frames)
        }
    }

    public static func nanosToFrames(_ nanos: UInt64, sampleRate: UInt64 = 44_100) -> UInt64 {
        let secs = nanos / 1_000_000_000
        let remNanos = nanos % 1_000_000_000
        return secs * sampleRate + (remNanos * sampleRate) / 1_000_000_000
    }

    /// Exact frame count -> nanoseconds (rounded up so nanosToFrames(framesToNanos(n)) == n).
    public static func framesToNanos(_ frames: UInt64, sampleRate: UInt64 = 44_100) -> UInt64 {
        let secs = frames / sampleRate
        let rem = frames % sampleRate
        let subNanos = (rem * 1_000_000_000 + sampleRate - 1) / sampleRate
        return secs * 1_000_000_000 + subNanos
    }

    public static func ntpParts(_ ntp: UInt64) -> (seconds: UInt32, fraction: UInt32) {
        (UInt32(truncatingIfNeeded: ntp >> 32), UInt32(truncatingIfNeeded: ntp))
    }
}

/// RTP control & timing packets for AirPlay 2 realtime audio.
public enum AirPlayRTP {
    /// Builds a 20-byte RTP Sync packet (0xD4).
    ///
    /// `dacRTP = rtpNow &- UInt32(bitPattern: latencyFrames)`
    /// - When `latencyFrames == 0`: HomePod baseline end-to-end latency is ~237 ms.
    /// - When `latencyFrames < 0` (e.g. -4410 = -100 ms, down to -7276 = -165 ms):
    ///   HomePod schedules DAC playback earlier, cutting end-to-end latency to ~95–140 ms!
    public static func syncPacket(
        first: Bool,
        rtpNow: UInt32,
        latencyFrames: Int32,
        ntpTimestamp: UInt64,
        syncFlag: UInt16 = 0x0007
    ) -> Data {
        let dacRTP = rtpNow &- UInt32(bitPattern: latencyFrames)
        let parts = MonotonicNTPClock.ntpParts(ntpTimestamp)
        var out = Data(capacity: 20)
        out.append(first ? 0x90 : 0x80)
        out.append(0xD4)
        appendBE(&out, syncFlag)
        appendBE(&out, dacRTP)
        appendBE(&out, parts.seconds)
        appendBE(&out, parts.fraction)
        appendBE(&out, rtpNow)
        return out
    }

    /// Builds a 32-byte NTP Timing Response (0xD3) answering a HomePod timing probe (0xD2).
    /// Echoes the exact sequence number (`request[2..<4]`) and originate timestamp (`request[24..<32]`).
    public static func timingResponse(to request: Data, receiveNTP: UInt64, sendNTP: UInt64) -> Data? {
        guard request.count >= 32 else { return nil }
        let base = request.startIndex
        guard request[base] == 0x80 && request[base + 1] == 0xD2 else { return nil }
        let recvParts = MonotonicNTPClock.ntpParts(receiveNTP)
        let sendParts = MonotonicNTPClock.ntpParts(sendNTP)
        var out = Data(capacity: 32)
        out.append(0x80)
        out.append(0xD3)
        // Echo exact sequence bytes [2..3] from HomePod's 0xD2 request!
        out.append(request[(base + 2)..<(base + 4)])
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        // Echo sender's transmit timestamp (bytes 24..<32) as reference timestamp
        out.append(request[(base + 24)..<(base + 32)])
        appendBE(&out, recvParts.seconds)
        appendBE(&out, recvParts.fraction)
        appendBE(&out, sendParts.seconds)
        appendBE(&out, sendParts.fraction)
        return out
    }

    /// Parses a retransmit request (0xD5) from the HomePod control port.
    public static func parseRetransmitRequest(_ data: Data) -> (lostSeq: UInt16, count: UInt16)? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        guard (data[base + 1] & 0x7F) == 0x55 else { return nil }
        let seq = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let count = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        return (seq, count)
    }

    /// Wraps a cached encrypted audio packet in a 0xD6 retransmit response.
    public static func retransmitPacket(originalAudioPacket: Data) -> Data {
        var out = Data(capacity: 4 + originalAudioPacket.count)
        out.append(0x80)
        out.append(0xD6)
        out.append(originalAudioPacket[originalAudioPacket.startIndex + 2 ..< originalAudioPacket.startIndex + 4])
        out.append(originalAudioPacket)
        return out
    }

    private static func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
