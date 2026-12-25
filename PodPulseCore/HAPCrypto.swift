import CryptoKit
import Foundation

public enum AirPlay2Error: LocalizedError, Sendable {
    case network(String)
    case pairingFailed(String)
    case rtspError(Int, String)
    case protocolError(String)
    case cryptoError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .network(let msg): return "网络错误: \(msg)"
        case .pairingFailed(let msg): return "配对失败: \(msg)"
        case .rtspError(let code, let msg): return "RTSP 错误 (\(code)): \(msg)"
        case .protocolError(let msg): return "协议错误: \(msg)"
        case .cryptoError(let msg): return "加密错误: \(msg)"
        case .cancelled: return "连接已停止"
        }
    }
}

/// HKDF-SHA512 derivation used by Apple HAP Pair-Setup.
public func hkdfSHA512(salt: String, info: String, secret: Data, byteCount: Int = 32) -> Data {
    let key = HKDF<SHA512>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: secret),
        salt: Data(salt.utf8),
        info: Data(info.utf8),
        outputByteCount: byteCount
    )
    return key.withUnsafeBytes { Data($0) }
}

/// 12-byte ChaCha20-Poly1305 nonce: 4 zero bytes + 8-byte little-endian counter.
public struct HAPCounterNonce: Sendable {
    public private(set) var counter: UInt64 = 0

    public init(counter: UInt64 = 0) {
        self.counter = counter
    }

    public var rawBytes: Data {
        var data = Data(repeating: 0, count: 4)
        var le = counter.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        return data
    }

    public var counterLE8: Data {
        var le = counter.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    public mutating func next() throws -> ChaChaPoly.Nonce {
        let bytes = rawBytes
        counter &+= 1
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

/// HAP encrypted TCP transport: chunks up to 1024 bytes, prefixed by 2-byte LE length (AAD), suffixed by 16-byte tag.
public final class HAPSession {
    private static let maxFrameLength = 1024
    private static let tagLength = 16

    private let outKey: SymmetricKey
    private let inKey: SymmetricKey
    private var outNonce = HAPCounterNonce()
    private var inNonce = HAPCounterNonce()
    private var receiveBuffer = Data()

    public init(outKey: Data, inKey: Data) {
        self.outKey = SymmetricKey(data: outKey)
        self.inKey = SymmetricKey(data: inKey)
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        var output = Data(capacity: plaintext.count + (plaintext.count / Self.maxFrameLength + 1) * 18)
        var offset = plaintext.startIndex
        while offset < plaintext.endIndex {
            let end = min(offset + Self.maxFrameLength, plaintext.endIndex)
            let chunkLen = UInt16(end - offset)
            var leLen = chunkLen.littleEndian
            let lengthBytes = withUnsafeBytes(of: &leLen) { Data($0) }
            let nonce = try outNonce.next()
            let sealed = try ChaChaPoly.seal(
                plaintext[offset..<end],
                using: outKey,
                nonce: nonce,
                authenticating: lengthBytes
            )
            output.append(lengthBytes)
            output.append(sealed.ciphertext)
            output.append(sealed.tag)
            offset = end
        }
        return output
    }

    public func decrypt(_ ciphertextChunk: Data) throws -> Data {
        receiveBuffer.append(ciphertextChunk)
        var plaintext = Data()
        while receiveBuffer.count >= 2 {
            let base = receiveBuffer.startIndex
            let length = Int(receiveBuffer[base]) | (Int(receiveBuffer[base + 1]) << 8)
            let frameEnd = base + 2 + length + Self.tagLength
            guard receiveBuffer.endIndex >= frameEnd else { break }

            let aad = receiveBuffer[base..<(base + 2)]
            let cipherSlice = receiveBuffer[(base + 2)..<(base + 2 + length)]
            let tagSlice = receiveBuffer[(base + 2 + length)..<frameEnd]

            do {
                let nonce = try inNonce.next()
                let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: cipherSlice, tag: tagSlice)
                let plain = try ChaChaPoly.open(box, using: inKey, authenticating: aad)
                plaintext.append(plain)
            } catch {
                receiveBuffer.removeAll(keepingCapacity: false)
                throw AirPlay2Error.cryptoError("HAP 帧解密认证失败")
            }
            receiveBuffer = Data(receiveBuffer[frameEnd...])
        }
        return plaintext
    }
}

/// AirPlay 2 realtime audio packet cipher:
/// RTP header (12B) || ChaCha20-Poly1305 ciphertext || Tag (16B) || LE counter (8B).
/// AAD = RTP header bytes 4..<12 (timestamp + SSRC).
public final class AudioPacketCipher {
    private let key: SymmetricKey
    private var nonce = HAPCounterNonce()

    public init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    public func seal(first: Bool, sequenceNumber: UInt16, timestamp: UInt32, ssrc: UInt32, payload: Data) throws -> Data {
        var header = Data(capacity: 12)
        header.append(0x80)
        header.append(first ? 0xE0 : 0x60)
        var seqBE = sequenceNumber.bigEndian
        var tsBE = timestamp.bigEndian
        var ssrcBE = ssrc.bigEndian
        withUnsafeBytes(of: &seqBE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsBE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &ssrcBE) { header.append(contentsOf: $0) }
        return try seal(rtpHeader: header, payload: payload)
    }

    public func seal(rtpHeader: Data, payload: Data) throws -> Data {
        precondition(rtpHeader.count == 12)
        let counterTrailer = nonce.counterLE8
        let chaNonce = try nonce.next()
        let aad = rtpHeader[rtpHeader.startIndex + 4 ..< rtpHeader.startIndex + 12]
        let sealed = try ChaChaPoly.seal(payload, using: key, nonce: chaNonce, authenticating: aad)
        var out = Data(capacity: 12 + payload.count + 24)
        out.append(rtpHeader)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        out.append(counterTrailer)
        return out
    }
}
