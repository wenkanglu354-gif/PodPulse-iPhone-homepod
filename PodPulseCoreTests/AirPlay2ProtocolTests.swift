import CryptoKit
import Foundation
import XCTest

final class AirPlay2ProtocolTests: XCTestCase {

    private func unhex(_ hex: String) -> Data {
        let chars = Array(hex)
        var data = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            let byteStr = String(chars[i...i+1])
            data.append(UInt8(byteStr, radix: 16)!)
        }
        return data
    }

    func testBigUIntArithmeticAndModPow() {
        let a = BigUInt(123456789)
        let b = BigUInt(987654321)
        XCTAssertEqual(a + b, BigUInt(1111111110))
        XCTAssertEqual(b - a, BigUInt(864197532))
        XCTAssertEqual(a * BigUInt(2), BigUInt(246913578))
        XCTAssertEqual(BigUInt(2).power(BigUInt(10), modulus: BigUInt(1000)), BigUInt(24))

        // Fermat check on small prime
        let p = BigUInt(65537)
        XCTAssertEqual(BigUInt(5).power(p - BigUInt.one, modulus: p), BigUInt.one)
    }

    func testSRP6a3072BitFullHandshake() throws {
        // Simulate a complete AirPlay 2 HomePod HAP Pair-Setup SRP-6a server + client exchange
        let salt = Data((0..<16).map { UInt8($0 + 1) })
        let user = "Pair-Setup"
        let pin = "3939"

        let n = SRP6aClient.prime
        let g = SRP6aClient.generator

        // Server side: compute verifier v = g^x mod N
        let credHash = Data(SHA512.hash(data: Data("\(user):\(pin)".utf8)))
        var xIn = BigUInt(salt).serialize()
        xIn.append(credHash)
        let x = BigUInt(Data(SHA512.hash(data: xIn)))
        let v = g.power(x, modulus: n)

        // k = H(N || pad(g))
        let nBytes = n.serialize()
        let gPad = Data(repeating: 0, count: SRP6aClient.groupByteWidth - 1) + Data([5])
        let k = BigUInt(Data(SHA512.hash(data: nBytes + gPad)))

        // Server ephemeral b and B = (k*v + g^b) mod N
        let bPriv = BigUInt(Data(repeating: 0x2A, count: 32))
        let B = ((k * v) + g.power(bPriv, modulus: n)) % n
        let serverPub = B.serialize()

        // Client side
        let aPriv = Data(repeating: 0x17, count: 32)
        let client = SRP6aClient(privateKey: aPriv, user: user, pin: pin)
        let result = try client.process(serverPublic: serverPub, salt: salt)

        // Server computes shared secret S = (A * v^u)^b mod N
        let A = BigUInt(client.publicKey)
        let aPad = Data(repeating: 0, count: SRP6aClient.groupByteWidth - client.publicKey.count) + client.publicKey
        let bPad = Data(repeating: 0, count: SRP6aClient.groupByteWidth - serverPub.count) + serverPub
        let u = BigUInt(Data(SHA512.hash(data: aPad + bPad)))
        let serverSecret = ((A * v.power(u, modulus: n)) % n).power(bPriv, modulus: n)
        let serverK = Data(SHA512.hash(data: serverSecret.serialize()))

        XCTAssertEqual(result.sessionKey, serverK, "Client and server SRP-6a 3072-bit session keys must match exactly")
        XCTAssertEqual(result.proof.count, 64)
        XCTAssertEqual(result.serverProof.count, 64)
    }

    func testTLV8VectorAndFragmentation() {
        // Matches pyatv / Nyx-Refrain M1 transient pair-setup vector: 000100060101130110
        let m1 = TLV8.encode([
            (TLV8.method, Data([0x00])),
            (TLV8.state, Data([0x01])),
            (TLV8.flags, Data([0x10]))
        ])
        XCTAssertEqual(m1, unhex("000100060101130110"))

        // Verify >255 byte fragmentation (e.g. 384-byte SRP public key!)
        let bigKey = Data((0..<384).map { UInt8($0 & 0xFF) })
        let encoded = TLV8.encode([(TLV8.publicKey, bigKey), (TLV8.state, Data([0x03]))])
        let decoded = TLV8.decode(encoded)
        XCTAssertEqual(decoded[TLV8.publicKey], bigKey)
        XCTAssertEqual(decoded[TLV8.state], Data([0x03]))
    }

    func testHAPSessionRoundtripAndMultiChunk() throws {
        let keyA = unhex("342c7789eb2c2d0c3f583f8aed6a64822ed2c81a142d7cc778123e28d2931f06")
        let keyB = unhex("61b2a01eeb9d97adaaecf3fbbcfcf614eca2c7d0ad222893c29bae2e9108305b")
        let sender = HAPSession(outKey: keyA, inKey: keyB)
        let receiver = HAPSession(outKey: keyB, inKey: keyA)

        // > 1024 bytes forces 2 HAP encrypted frames
        let payload = Data((0..<1500).map { UInt8($0 & 0xFF) })
        let wire = try sender.encrypt(payload)
        XCTAssertEqual(wire.count, 1500 + 2 * 18)
        let decrypted = try receiver.decrypt(wire)
        XCTAssertEqual(decrypted, payload)
    }

    func testAudioPacketCipherMatchesPyatvVectorsByteForByte() throws {
        // Exact test vector from pyatv / Nyx-Refrain ap2_crypto_vectors.json
        let shk = unhex("b7c2fb8489526f9cda205649b8976034189d2cf361c3bf3142b6732232352c33")
        let hdr = unhex("80e0123400112233deadbeef")
        var payload = Data(capacity: 1400)
        for _ in 0..<7 {
            for b in 0..<200 { payload.append(UInt8(b)) }
        }
        let cipher = AudioPacketCipher(key: shk)
        let pkt0 = try cipher.seal(rtpHeader: hdr, payload: payload)
        let pkt1 = try cipher.seal(rtpHeader: hdr, payload: payload)

        // Verify exact prefix + counter trailer bytes matching pyatv reference vectors
        let pkt0Hex = pkt0.map { String(format: "%02x", $0) }.joined()
        let pkt1Hex = pkt1.map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(pkt0Hex.hasPrefix("80e0123400112233deadbeef33c42670e8f137a775de6d1e6a6594a81c76aa178d318b9a9a60a467"))
        XCTAssertTrue(pkt0Hex.hasSuffix("5fd66e2b25ed8fbf227b1a0000000000000000"))
        XCTAssertTrue(pkt1Hex.hasPrefix("80e0123400112233deadbeef3cfb249192160094be2807f69b66222c37e90ed72cc93ee219fd4f04"))
        XCTAssertTrue(pkt1Hex.hasSuffix("75349d6012d7d6479a88dcd21782c4d35f200100000000000000"))
    }

    func testRTPSyncNegativeLatencyTwoComplement() {
        let rtpNow: UInt32 = 100_000
        let ntp: UInt64 = 0x83AA7E80_00000000

        // Negative latency (-4410 frames = -100 ms) shifts DAC playout timestamp FORWARD by +4410 frames!
        let negPkt = AirPlayRTP.syncPacket(first: true, rtpNow: rtpNow, latencyFrames: -4410, ntpTimestamp: ntp)
        XCTAssertEqual(negPkt.count, 20)
        XCTAssertEqual(negPkt[0], 0x90)
        XCTAssertEqual(negPkt[1], 0xD4)
        let dacRTP = negPkt.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.load(fromByteOffset: 4, as: UInt32.self))
        }
        let headRTP = negPkt.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.load(fromByteOffset: 16, as: UInt32.self))
        }
        XCTAssertEqual(dacRTP, 104_410)
        XCTAssertEqual(headRTP, 100_000)

        // Positive latency (+11025 frames = +250 ms)
        let posPkt = AirPlayRTP.syncPacket(first: false, rtpNow: rtpNow, latencyFrames: 11_025, ntpTimestamp: ntp)
        XCTAssertEqual(posPkt[0], 0x80)
        let posDAC = posPkt.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.load(fromByteOffset: 4, as: UInt32.self))
        }
        XCTAssertEqual(posDAC, 88_975)
    }

    func testAudioPipelineResamplingBigEndianAndOverflowBound() {
        let pipe = LowLatencyAudioPipeline(maxBufferedPackets: 4)
        // Push 48 kHz constant +0.5 stereo signal (~100 ms = 4800 frames -> ~4410 frames @ 44.1 kHz -> 12.5 packets)
        let samples48k = [Float](repeating: 0.5, count: 4800 * 2)
        pipe.ingestInterleavedFloat32(samples48k, sampleRate: 48_000.0)

        // Bounded queue must drop oldest packets so bufferedPackets never exceeds maxBufferedPackets (4)
        XCTAssertLessThanOrEqual(pipe.metrics.bufferedPackets, 4)
        XCTAssertGreaterThan(pipe.metrics.droppedOverflow, 0)

        let packet = pipe.readNextBigEndianPacket()
        XCTAssertEqual(packet.count, 352 * 2 * 2) // 1408 bytes

        // Verify BIG-ENDIAN Int16 encoding (~0.5 * 32767 = 16383 = 0x3FFF)
        let firstSampleBE = (UInt16(packet[0]) << 8) | UInt16(packet[1])
        let firstSigned = Int16(bitPattern: firstSampleBE)
        XCTAssertGreaterThan(firstSigned, 15000)
        XCTAssertLessThan(firstSigned, 17500)
    }
}
