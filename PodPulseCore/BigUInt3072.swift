import Foundation

/// Self-contained arbitrary-precision unsigned integer for 3072-bit SRP-6a.
/// Zero external dependencies; uses 32-bit limbs in little-endian order.
public struct BigUInt: Equatable, Comparable, Sendable {
    /// Limbs stored least-significant first. Normalized so the top limb is non-zero (empty == 0).
    internal var limbs: [UInt32]

    public static let zero = BigUInt(limbs: [])
    public static let one = BigUInt(limbs: [1])

    internal init(limbs: [UInt32]) {
        var trimmed = limbs
        while let last = trimmed.last, last == 0 {
            trimmed.removeLast()
        }
        self.limbs = trimmed
    }

    public init(_ value: UInt64) {
        if value == 0 {
            self.limbs = []
        } else if value <= UInt32.max {
            self.limbs = [UInt32(value)]
        } else {
            self.limbs = [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
        }
    }

    public init(_ data: Data) {
        let bytes = Array(data)
        var start = 0
        while start < bytes.count && bytes[start] == 0 {
            start += 1
        }
        if start == bytes.count {
            self.init(limbs: [])
            return
        }
        let significant = bytes[start...]
        let count = significant.count
        var result: [UInt32] = []
        result.reserveCapacity((count + 3) / 4)
        var idx = significant.endIndex
        while idx > significant.startIndex {
            let chunkStart = max(significant.startIndex, idx - 4)
            var word: UInt32 = 0
            for i in chunkStart..<idx {
                word = (word << 8) | UInt32(significant[i])
            }
            result.append(word)
            idx = chunkStart
        }
        self.init(limbs: result)
    }

    public init?(hex: String) {
        let cleaned = hex.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\n", with: "")
        guard !cleaned.isEmpty else {
            self.init(limbs: [])
            return
        }
        let padded = cleaned.count % 2 == 1 ? "0" + cleaned : cleaned
        var bytes = Data(capacity: padded.count / 2)
        var idx = padded.startIndex
        while idx < padded.endIndex {
            let next = padded.index(idx, offsetBy: 2)
            guard let byte = UInt8(padded[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        self.init(bytes)
    }

    public var isZero: Bool { limbs.isEmpty }

    public var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    public func bit(at index: Int) -> Bool {
        let limbIdx = index / 32
        guard limbIdx < limbs.count else { return false }
        return ((limbs[limbIdx] >> (index % 32)) & 1) != 0
    }

    /// Minimal big-endian serialization (empty Data for 0).
    public func serialize() -> Data {
        guard !limbs.isEmpty else { return Data() }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limbs.count * 4)
        for limb in limbs.reversed() {
            bytes.append(UInt8((limb >> 24) & 0xFF))
            bytes.append(UInt8((limb >> 16) & 0xFF))
            bytes.append(UInt8((limb >> 8) & 0xFF))
            bytes.append(UInt8(limb & 0xFF))
        }
        var firstNonZero = 0
        while firstNonZero < bytes.count && bytes[firstNonZero] == 0 {
            firstNonZero += 1
        }
        return Data(bytes[firstNonZero...])
    }

    public static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    public static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        let n = max(lhs.limbs.count, rhs.limbs.count)
        var out = [UInt32](repeating: 0, count: n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            out[i] = UInt32(truncatingIfNeeded: sum)
            carry = sum >> 32
        }
        out[n] = UInt32(truncatingIfNeeded: carry)
        return BigUInt(limbs: out)
    }

    /// Assumes lhs >= rhs.
    public static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(lhs >= rhs, "BigUInt underflow")
        var out = [UInt32](repeating: 0, count: lhs.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<lhs.limbs.count {
            let a = Int64(lhs.limbs[i])
            let b = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += (Int64(1) << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            out[i] = UInt32(diff)
        }
        return BigUInt(limbs: out)
    }

    public static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var out = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            let a = UInt64(lhs.limbs[i])
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(truncatingIfNeeded: prod)
                carry = prod >> 32
            }
            out[i + rhs.limbs.count] = UInt32(truncatingIfNeeded: UInt64(out[i + rhs.limbs.count]) + carry)
        }
        return BigUInt(limbs: out)
    }

    public static func ^ (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        let n = max(lhs.limbs.count, rhs.limbs.count)
        var out = [UInt32](repeating: 0, count: n)
        for i in 0..<n {
            let a = i < lhs.limbs.count ? lhs.limbs[i] : 0
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            out[i] = a ^ b
        }
        return BigUInt(limbs: out)
    }

    public func shiftedLeft(by bits: Int) -> BigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        var out = [UInt32](repeating: 0, count: limbs.count + wordShift + 1)
        if bitShift == 0 {
            for i in 0..<limbs.count {
                out[i + wordShift] = limbs[i]
            }
        } else {
            var carry: UInt32 = 0
            for i in 0..<limbs.count {
                let v = limbs[i]
                out[i + wordShift] = (v << bitShift) | carry
                carry = v >> (32 - bitShift)
            }
            out[limbs.count + wordShift] = carry
        }
        return BigUInt(limbs: out)
    }

    /// Fast remainder of `self / divisor` using 32-bit word-by-word Knuth-style trial quotient (base 2^32).
    public static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(!rhs.isZero, "Division by zero")
        if lhs < rhs { return lhs }
        if lhs == rhs { return .zero }

        if rhs.limbs.count == 1 {
            let d = UInt64(rhs.limbs[0])
            var rem: UInt64 = 0
            for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
                rem = ((rem << 32) | UInt64(lhs.limbs[i])) % d
            }
            return BigUInt(rem)
        }

        // Normalize so top bit of divisor's most-significant limb is 1
        let n = rhs.limbs.count
        let shift = rhs.limbs[n - 1].leadingZeroBitCount
        var u = lhs.shiftedLeft(by: shift).limbs
        let v = rhs.shiftedLeft(by: shift).limbs
        let m = u.count - n
        u.append(0) // extra top limb

        let vTop = UInt64(v[n - 1])
        let vNext = UInt64(v[n - 2])

        for j in stride(from: m, through: 0, by: -1) {
            let uHi = UInt64(u[j + n])
            let uMid = UInt64(u[j + n - 1])
            let uLo = UInt64(u[j + n - 2])

            let num = (uHi << 32) | uMid
            var qHat = uHi == vTop ? 0xFFFF_FFFF : (num / vTop)
            var rHat = uHi == vTop ? (num &- qHat &* vTop) : (num % vTop)

            while qHat > 0 {
                if rHat < 0x1_0000_0000 && (qHat &* vNext) > ((rHat << 32) | uLo) {
                    qHat -= 1
                    rHat += vTop
                } else {
                    break
                }
            }

            // Multiply and subtract: u[j...j+n] -= qHat * v[0..<n]
            var borrow: Int64 = 0
            var mulCarry: UInt64 = 0
            for i in 0..<n {
                let prod = qHat &* UInt64(v[i]) &+ mulCarry
                mulCarry = prod >> 32
                let prodLow = Int64(prod & 0xFFFF_FFFF)
                let diff = Int64(u[j + i]) - prodLow - borrow
                if diff < 0 {
                    u[j + i] = UInt32(truncatingIfNeeded: diff &+ (Int64(1) << 32))
                    borrow = 1
                } else {
                    u[j + i] = UInt32(truncatingIfNeeded: diff)
                    borrow = 0
                }
            }
            let topDiff = Int64(u[j + n]) - Int64(mulCarry) - borrow
            if topDiff < 0 {
                // qHat was 1 too large; add v back
                u[j + n] = UInt32(truncatingIfNeeded: topDiff &+ (Int64(1) << 32))
                var carry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[j + i]) + UInt64(v[i]) + carry
                    u[j + i] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                u[j + n] = u[j + n] &+ UInt32(truncatingIfNeeded: carry)
            } else {
                u[j + n] = UInt32(truncatingIfNeeded: topDiff)
            }
        }

        // Unnormalize remainder u[0..<n] >> shift
        var remLimbs = Array(u[0..<n])
        if shift > 0 {
            var carry: UInt32 = 0
            for i in stride(from: n - 1, through: 0, by: -1) {
                let nextCarry = remLimbs[i] << (32 - shift)
                remLimbs[i] = (remLimbs[i] >> shift) | carry
                carry = nextCarry
            }
        }
        return BigUInt(limbs: remLimbs)
    }

    /// Modular exponentiation: (self ^ exponent) mod modulus.
    public func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero, "Modulus cannot be zero")
        if modulus == .one { return .zero }
        var result = BigUInt.one
        var base = self % modulus
        let bits = exponent.bitWidth
        for i in 0..<bits {
            if exponent.bit(at: i) {
                result = (result * base) % modulus
            }
            if i + 1 < bits {
                base = (base * base) % modulus
            }
        }
        return result
    }
}
