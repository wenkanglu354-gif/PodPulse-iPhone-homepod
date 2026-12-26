import CryptoKit
import Darwin
import Foundation

/// Represents one connected HomePod / AirPlay 2 speaker endpoint inside a single or stereo-pair session.
private final class AirPlay2Endpoint: @unchecked Sendable {
    let label: String
    let host: String
    let port: UInt16
    let pin: String
    let isSecondary: Bool

    let rtsp: RTSPClient
    let timingSocket: UDPClientSocket
    let controlSocket: UDPClientSocket
    let audioSocket: UDPClientSocket
    var eventSocket: TCPClientSocket?
    let cipher: AudioPacketCipher
    let remoteControlAddr: sockaddr_storage
    let baseSeq: UInt16

    let backlogLock = NSLock()
    var backlogSeqs = [UInt16](repeating: 0, count: 1024)
    var backlogPkts = [Data?](repeating: nil, count: 1024)

    var retransmitRequests: UInt64 = 0
    var timingResponses: UInt64 = 0
    var lastFeedbackRTTMs: Double = 0

    init(
        label: String,
        host: String,
        port: UInt16,
        pin: String,
        isSecondary: Bool,
        rtsp: RTSPClient,
        timingSocket: UDPClientSocket,
        controlSocket: UDPClientSocket,
        audioSocket: UDPClientSocket,
        eventSocket: TCPClientSocket?,
        cipher: AudioPacketCipher,
        remoteControlAddr: sockaddr_storage,
        baseSeq: UInt16
    ) {
        self.label = label
        self.host = host
        self.port = port
        self.pin = pin
        self.isSecondary = isSecondary
        self.rtsp = rtsp
        self.timingSocket = timingSocket
        self.controlSocket = controlSocket
        self.audioSocket = audioSocket
        self.eventSocket = eventSocket
        self.cipher = cipher
        self.remoteControlAddr = remoteControlAddr
        self.baseSeq = baseSeq
    }

    func storeBacklog(seq: UInt16, packet: Data) {
        let slot = Int(seq) & 1023
        backlogLock.lock()
        backlogSeqs[slot] = seq
        backlogPkts[slot] = packet
        backlogLock.unlock()
    }

    func fetchBacklog(seq: UInt16) -> Data? {
        let slot = Int(seq) & 1023
        backlogLock.lock()
        defer { backlogLock.unlock() }
        return backlogSeqs[slot] == seq ? backlogPkts[slot] : nil
    }

    func closeAll(sendTeardown: Bool) {
        if sendTeardown {
            _ = try? rtsp.rtspRequest(
                method: "TEARDOWN",
                extraHeaders: [("Session", "0")],
                timeoutSeconds: 1.2,
                allowNon200: true
            )
        }
        timingSocket.close()
        controlSocket.close()
        audioSocket.close()
        eventSocket?.close()
        rtsp.close()
    }
}

/// Full AirPlay 2 Realtime Audio Low-Latency Sender supporting BOTH single HomePod 2
/// AND phase-locked Dual-HomePod Stereo Pairs (Left + Right synchronized on ONE shared NTP/RTP clock!).
public final class AirPlay2Sender: @unchecked Sendable {
    public static let sampleRate: UInt64 = 44_100
    public static let framesPerPacket: Int = 352
    public static let packetDurationNanos: UInt64 = 7_981_859 // 352 / 44100 s
    /// Send packets 65ms ahead of nominal RTP time so 2-hop Wi-Fi jitter & retransmits (0xD5 -> 0xD6)
    /// always arrive well before HomePod's DAC playout deadline (adds 0ms to end-to-end latency!).
    private static let wifiPrefillNanos: UInt64 = 65_000_000
    /// Stagger Left & Right UDP transmits by 3.5 ms in stereo pair mode to halve peak Wi-Fi burst contention
    /// (both packets still carry the exact same RTP timestamp -> 0ms phase shift!).
    private static let stereoStaggerNanos: UInt64 = 3_500_000

    public let host: String
    public let port: UInt16
    public let speakerName: String
    public let secondaryHost: String?
    public let secondaryPort: UInt16
    public let secondaryName: String?
    public let pin: String
    public let pipeline: LowLatencyAudioPipeline

    public var isStereoPair: Bool {
        if let s = secondaryHost, !s.isEmpty { return true }
        return false
    }

    private let stateLock = NSLock()
    private var endpoints: [AirPlay2Endpoint] = []
    private var clock = MonotonicNTPClock()
    private var startMonotonicNanos: UInt64 = 0
    private var rtpOrigin: UInt32 = 0

    private var running = false
    private var timingActive = false
    private var stopped = false
    private var _latencyFrames: Int32
    private var _rightTrimFrames: Int32
    private var _swapStereoChannels: Bool
    private var _volumePercent: Double
    private var forceSyncImmediate = false

    // Telemetry counters
    private var packetsSent: UInt64 = 0
    private var currentPPS: Double = 0

    public var onLog: ((String) -> Void)?
    public var onTelemetry: ((StreamTelemetry) -> Void)?
    public var onDisconnect: ((Error?) -> Void)?
    public var onSpeakerVolumeChanged: ((Double) -> Void)?

    public init(
        host: String,
        port: UInt16 = 7000,
        speakerName: String = "HomePod",
        secondaryHost: String? = nil,
        secondaryPort: UInt16 = 7000,
        secondaryName: String? = nil,
        pin: String = "3939",
        initialSyncOffsetMs: Int = LatencyPreset.gaming.syncOffsetMs,
        initialVolumePercent: Double = 45.0,
        swapStereoChannels: Bool = false,
        rightChannelTrimMs: Int = 0,
        pipeline: LowLatencyAudioPipeline
    ) {
        self.host = host
        self.port = port
        self.speakerName = speakerName
        self.secondaryHost = (secondaryHost?.isEmpty == false) ? secondaryHost : nil
        self.secondaryPort = secondaryPort
        self.secondaryName = secondaryName
        self.pin = pin.isEmpty ? "3939" : pin
        let clampedMs = max(-165, min(1500, initialSyncOffsetMs))
        self._latencyFrames = Int32(Double(clampedMs) * 44.1)
        let clampedTrim = max(-30, min(30, rightChannelTrimMs))
        self._rightTrimFrames = Int32(Double(clampedTrim) * 44.1)
        self._swapStereoChannels = swapStereoChannels
        self._volumePercent = initialVolumePercent
        self.pipeline = pipeline
    }

    deinit { stop() }

    public var isStreaming: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running && !stopped
    }

    public func updateSyncOffset(ms: Int) {
        let clamped = max(-165, min(1500, ms))
        let frames = Int32(Double(clamped) * 44.1)
        stateLock.lock()
        _latencyFrames = frames
        forceSyncImmediate = true
        stateLock.unlock()
        log("实时调整同步偏移: \(clamped) ms (预估端到端约 \(max(60, 237 + clamped)) ms)")
    }

    public func updateSwapStereoChannels(_ swap: Bool) {
        stateLock.lock()
        _swapStereoChannels = swap
        stateLock.unlock()
        log(swap ? "已互换立体声左右声道 (R ⇄ L)" : "已恢复默认左右声道 (L / R)")
    }

    public func updateRightChannelTrim(ms: Int) {
        let clamped = max(-30, min(30, ms))
        stateLock.lock()
        _rightTrimFrames = Int32(Double(clamped) * 44.1)
        forceSyncImmediate = true
        stateLock.unlock()
    }

    public func setVolume(percent: Double) {
        let clamped = max(0, min(100, percent))
        stateLock.lock()
        _volumePercent = clamped
        let eps = endpoints
        let active = running && !stopped
        stateLock.unlock()

        guard active, !eps.isEmpty else { return }
        let db = Self.percentToDecibels(clamped)
        let body = Data(String(format: "volume: %.1f", db).utf8)
        for ep in eps {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    _ = try ep.rtsp.rtspRequest(
                        method: "SET_PARAMETER",
                        contentType: "text/parameters",
                        body: body,
                        timeoutSeconds: 2.5
                    )
                } catch {
                    self?.log("[\(ep.label)] 音量调节失败: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Connect & Synchronized Handshake

    public func connectAndStart() throws {
        stateLock.lock()
        if stopped { stateLock.unlock(); throw AirPlay2Error.cancelled }
        self.clock = MonotonicNTPClock()
        self.timingActive = true
        stateLock.unlock()

        let targets: [(label: String, host: String, port: UInt16, isSecondary: Bool)]
        if let secHost = secondaryHost {
            targets = [
                (label: "\(speakerName) [左]", host: host, port: port, isSecondary: false),
                (label: "\(secondaryName ?? "HomePod 右") [右]", host: secHost, port: secondaryPort, isSecondary: true)
            ]
            log("启动双 HomePod 2 立体声同步握手: \(host) (左) + \(secHost) (右)...")
        } else {
            targets = [(label: speakerName, host: host, port: port, isSecondary: false)]
            log("正在连接 \(speakerName) (\(host):\(port))...")
        }

        // Perform HAP pairing + SETUP #1 + Events + SETUP #2 in parallel on all targets sharing ONE NTP clock!
        var built = [AirPlay2Endpoint?](repeating: nil, count: targets.count)
        var errors = [Error?](repeating: nil, count: targets.count)
        let group = DispatchGroup()
        let resultLock = NSLock()

        for (idx, t) in targets.enumerated() {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let ep = try self.handshakeEndpoint(label: t.label, host: t.host, port: t.port, isSecondary: t.isSecondary)
                    resultLock.lock()
                    built[idx] = ep
                    resultLock.unlock()
                } catch {
                    resultLock.lock()
                    errors[idx] = error
                    resultLock.unlock()
                }
                group.leave()
            }
        }
        group.wait()

        // If any endpoint failed, tear down any that succeeded
        if let firstErr = errors.compactMap({ $0 }).first {
            for ep in built.compactMap({ $0 }) {
                ep.closeAll(sendTeardown: false)
            }
            throw firstErr
        }

        let readyEndpoints = built.compactMap { $0 }
        guard readyEndpoints.count == targets.count else {
            throw AirPlay2Error.protocolError("部分扬声器握手未完成")
        }

        // Establish ONE shared start anchor + ONE shared rtpOrigin for sample-accurate stereo phase lock!
        let startMono = MonotonicNTPClock.monotonicNanoseconds() + 200_000_000 // 200ms lead-in for parallel RECORD+FLUSH
        let initialRTP = clock.rtpTimestamp(atMonotonicNanos: startMono)

        stateLock.lock()
        if stopped {
            stateLock.unlock()
            readyEndpoints.forEach { $0.closeAll(sendTeardown: false) }
            throw AirPlay2Error.cancelled
        }
        self.endpoints = readyEndpoints
        self.startMonotonicNanos = startMono
        self.rtpOrigin = initialRTP
        self.running = true
        self.packetsSent = 0
        self.currentPPS = 0
        let initVol = self._volumePercent
        let initLatFrames = self._latencyFrames
        stateLock.unlock()

        // Send SET_PARAMETER volume -> RECORD -> POST /feedback -> FLUSH in parallel with identical initialRTP!
        let volDB = Self.percentToDecibels(initVol)
        let volBody = Data(String(format: "volume: %.1f", volDB).utf8)
        var startErrors = [Error?](repeating: nil, count: readyEndpoints.count)
        let startGroup = DispatchGroup()
        for (idx, ep) in readyEndpoints.enumerated() {
            startGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    _ = try? ep.rtsp.rtspRequest(
                        method: "SET_PARAMETER",
                        contentType: "text/parameters",
                        body: volBody
                    )
                    _ = try ep.rtsp.rtspRequest(method: "RECORD")
                    _ = try? ep.rtsp.rtspRequest(method: "POST", uri: "/feedback", allowNon200: true)
                    _ = try ep.rtsp.rtspRequest(
                        method: "FLUSH",
                        extraHeaders: [
                            ("Range", "npt=0-"),
                            ("Session", "0"),
                            ("RTP-Info", "seq=\(ep.baseSeq);rtptime=\(initialRTP)")
                        ]
                    )
                } catch {
                    resultLock.lock()
                    startErrors[idx] = error
                    resultLock.unlock()
                }
                startGroup.leave()
            }
        }
        startGroup.wait()

        if let err = startErrors.compactMap({ $0 }).first {
            stop()
            throw err
        }

        // Launch control & feedback threads per endpoint (userInteractive so retransmit 0xD5 -> 0xD6 responds in <1ms)
        for ep in readyEndpoints {
            spawnThread(name: "podpulse.ctrl.\(ep.isSecondary ? "R" : "L")", qos: .userInteractive) { [weak self] in
                self?.controlLoop(endpoint: ep)
            }
            spawnThread(name: "podpulse.fb.\(ep.isSecondary ? "R" : "L")", qos: .utility) { [weak self] in
                self?.feedbackLoop(endpoint: ep)
            }
        }

        // Launch ONE unified mach_wait_until audio pacing loop driving both Left & Right in exact phase lock!
        spawnThread(name: "podpulse.audio", qos: .userInteractive) { [weak self] in
            self?.audioPacingLoop(endpoints: readyEndpoints)
        }

        let modeTag = isStereoPair ? "双 HomePod 2 立体声对" : "单台 HomePod 2"
        log("\(modeTag) 低延迟流已启动 (偏移 \(Int(Double(initLatFrames) / 44.1)) ms) 🎉")
        emitTelemetry(status: isStereoPair ? "立体声低延迟串流中" : "低延迟串流中")
    }

    private func handshakeEndpoint(label: String, host: String, port: UInt16, isSecondary: Bool) throws -> AirPlay2Endpoint {
        let tcp = try TCPClientSocket(host: host, port: port, timeoutSeconds: 5.0)
        let client = RTSPClient(socket: tcp)

        do {
            log("[\(label)] HAP 瞬态配对 (SRP-6a)...")
            let keys = try performTransientPairing(over: client, label: label)
            client.enableEncryption(writeKey: keys.write, readKey: keys.read)
            _ = try? client.rtspRequest(method: "GET", uri: "/info", timeoutSeconds: 3.0, allowNon200: true)

            let useIPv6 = client.isIPv6
            let timing = try UDPClientSocket(ipv6: useIPv6, lowLatencyVoiceQoS: true)
            let control = try UDPClientSocket(ipv6: useIPv6, lowLatencyVoiceQoS: true)
            let audio = try UDPClientSocket(ipv6: useIPv6, lowLatencyVoiceQoS: true)

            var streamKeyBytes = [UInt8](repeating: 0, count: 32)
            for i in 0..<32 { streamKeyBytes[i] = UInt8.random(in: 0...255) }
            let streamKey = Data(streamKeyBytes)

            // Temporary timing holder before endpoint object exists
            let timingCounter = TimingCounterBox()
            spawnThread(name: "podpulse.timing.\(isSecondary ? "R" : "L")", qos: .userInteractive) { [weak self] in
                self?.timingLoop(socket: timing, counterBox: timingCounter)
            }

            let setup1Body: [String: Any] = [
                "deviceID": "AA:BB:CC:DD:EE:FF",
                "sessionUUID": UUID().uuidString,
                "timingPort": Int(timing.localPort),
                "timingProtocol": "NTP",
                "isMultiSelectAirPlay": true,
                "groupContainsGroupLeader": false,
                "macAddress": "AA:BB:CC:DD:EE:FF",
                "model": "iPhone16,2",
                "name": "PodPulse LowLatency",
                "osBuildVersion": "22A3354",
                "osName": "iPhone OS",
                "osVersion": "18.0",
                "senderSupportsRelay": false,
                "sourceVersion": "745.83.1",
                "statsCollectionEnabled": false
            ]
            let setup1Resp = try client.rtspPlistRequest(method: "SETUP", plistDictionary: setup1Body)
            let setup1Dict = try RTSPClient.decodePlist(setup1Resp.body)
            log("[\(label)] SETUP #1 OK (eventPort=\(setup1Dict["eventPort"] ?? "nil"))")

            var evSocket: TCPClientSocket? = nil
            if let eventPortNum = setup1Dict["eventPort"] as? NSNumber, eventPortNum.uint16Value > 0 {
                evSocket = openEventsChannel(host: host, port: eventPortNum.uint16Value, sharedSecret: client.sharedSecret, label: label)
            }

            let streamDict: [String: Any] = [
                "audioFormat": 0x800,
                "audioMode": "default",
                "controlPort": Int(control.localPort),
                "ct": 1,
                "isMedia": true,
                "latencyMax": 88200,
                "latencyMin": 11025,
                "shk": streamKey,
                "spf": Self.framesPerPacket,
                "sr": Int(Self.sampleRate),
                "type": 0x60,
                "supportsDynamicStreamID": false,
                "streamConnectionID": Int(client.sessionID)
            ]
            let setup2Resp = try client.rtspPlistRequest(method: "SETUP", plistDictionary: ["streams": [streamDict]])
            let setup2Dict = try RTSPClient.decodePlist(setup2Resp.body)

            guard let streams = setup2Dict["streams"] as? [[String: Any]],
                  let granted = streams.first,
                  let dataPort = (granted["dataPort"] as? NSNumber)?.uint16Value,
                  let remoteControlPort = (granted["controlPort"] as? NSNumber)?.uint16Value else {
                timing.close(); control.close(); audio.close(); evSocket?.close()
                throw AirPlay2Error.protocolError("[\(label)] SETUP #2 未返回端口")
            }

            try audio.connect(host: host, port: dataPort)
            let ctrlAddr = try UDPClientSocket.resolveAddress(host: host, port: remoteControlPort, preferIPv6: useIPv6)
            log("[\(label)] SETUP #2 OK (data=\(dataPort), ctrl=\(remoteControlPort))")

            let ep = AirPlay2Endpoint(
                label: label,
                host: host,
                port: port,
                pin: pin,
                isSecondary: isSecondary,
                rtsp: client,
                timingSocket: timing,
                controlSocket: control,
                audioSocket: audio,
                eventSocket: evSocket,
                cipher: AudioPacketCipher(key: streamKey),
                remoteControlAddr: ctrlAddr,
                baseSeq: UInt16.random(in: 0...UInt16.max)
            )
            timingCounter.attach(endpoint: ep)
            return ep
        } catch {
            client.close()
            throw error
        }
    }

    private final class TimingCounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: UInt64 = 0
        private weak var endpoint: AirPlay2Endpoint?

        func increment() {
            lock.lock()
            if let ep = endpoint {
                ep.timingResponses += 1
            } else {
                pending += 1
            }
            lock.unlock()
        }

        func attach(endpoint: AirPlay2Endpoint) {
            lock.lock()
            self.endpoint = endpoint
            endpoint.timingResponses += pending
            pending = 0
            lock.unlock()
        }
    }

    // MARK: - HAP Transient Pairing (SRP-6a)

    private func performTransientPairing(over client: RTSPClient, label: String) throws -> (write: Data, read: Data) {
        _ = try? client.httpRequest(method: "POST", uri: "/pair-pin-start")

        let m1Body = TLV8.encode([
            (TLV8.method, Data([0x00])),
            (TLV8.state, Data([0x01])),
            (TLV8.flags, Data([0x10]))
        ])
        let m2Resp = try client.httpRequest(method: "POST", uri: "/pair-setup", body: m1Body)
        guard m2Resp.statusCode == 200 else {
            throw AirPlay2Error.pairingFailed("[\(label)] M2 HTTP \(m2Resp.statusCode) — 请确认「家庭」App 已设为「同一网络上的任何人」")
        }
        let m2 = TLV8.decode(m2Resp.body)
        if let err = m2[TLV8.error] {
            throw AirPlay2Error.pairingFailed("[\(label)] HomePod 拒绝配对 (HAP Error \(err.first ?? 0))")
        }
        guard let salt = m2[TLV8.salt], let serverPub = m2[TLV8.publicKey] else {
            throw AirPlay2Error.pairingFailed("[\(label)] M2 缺少 salt 或公钥")
        }

        var privBytes = [UInt8](repeating: 0, count: 32)
        for i in 0..<32 { privBytes[i] = UInt8.random(in: 0...255) }
        let srp = SRP6aClient(privateKey: Data(privBytes), user: "Pair-Setup", pin: pin)
        let srpResult = try srp.process(serverPublic: serverPub, salt: salt)

        let m3Body = TLV8.encode([
            (TLV8.state, Data([0x03])),
            (TLV8.publicKey, srp.publicKey),
            (TLV8.proof, srpResult.proof)
        ])
        let m4Resp = try client.httpRequest(method: "POST", uri: "/pair-setup", body: m3Body)
        let m4 = TLV8.decode(m4Resp.body)
        if let err = m4[TLV8.error] {
            throw AirPlay2Error.pairingFailed("[\(label)] M4 认证失败 (HAP Error \(err.first ?? 0))")
        }

        client.sharedSecret = srpResult.sessionKey
        let writeKey = hkdfSHA512(salt: "Control-Salt", info: "Control-Write-Encryption-Key", secret: srpResult.sessionKey)
        let readKey = hkdfSHA512(salt: "Control-Salt", info: "Control-Read-Encryption-Key", secret: srpResult.sessionKey)
        return (writeKey, readKey)
    }

    // MARK: - Encrypted Events Channel

    private func openEventsChannel(host: String, port: UInt16, sharedSecret: Data, label: String) -> TCPClientSocket? {
        var connected: TCPClientSocket?
        for _ in 0..<4 where connected == nil {
            if let s = try? TCPClientSocket(host: host, port: port, timeoutSeconds: 2.0) {
                connected = s
            } else {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        guard let evSock = connected else {
            log("[\(label)] Events 端口 \(port) 未连接，继续启动")
            return nil
        }

        let outKey = hkdfSHA512(salt: "Events-Salt", info: "Events-Read-Encryption-Key", secret: sharedSecret)
        let inKey = hkdfSHA512(salt: "Events-Salt", info: "Events-Write-Encryption-Key", secret: sharedSecret)
        let evHAP = HAPSession(outKey: outKey, inKey: inKey)

        spawnThread(name: "podpulse.events", qos: .utility) { [weak self] in
            var plainBuf = Data()
            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            while self?.isStreaming ?? false || (self?.isTimingRunning ?? false) {
                do {
                    let chunk = try evSock.receive(maxBytes: 4096, timeoutSeconds: 0.8)
                    let plain = try evHAP.decrypt(chunk)
                    plainBuf.append(plain)

                    while let range = plainBuf.range(of: sep) {
                        let headerData = plainBuf[plainBuf.startIndex..<range.lowerBound]
                        let headStr = String(data: headerData, encoding: .utf8) ?? ""
                        let lines = headStr.components(separatedBy: "\r\n")
                        var clen = 0
                        var cseqLine: String?
                        for l in lines {
                            let low = l.lowercased()
                            if low.hasPrefix("content-length:") {
                                clen = Int(l.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
                            } else if low.hasPrefix("cseq:") {
                                cseqLine = l
                            }
                        }
                        let total = range.upperBound - plainBuf.startIndex + clen
                        guard plainBuf.count >= total else { break }
                        let body = Data(plainBuf[range.upperBound..<(range.upperBound + clen)])
                        plainBuf = Data(plainBuf[(range.upperBound + clen)...])

                        if !body.isEmpty, let dict = try? RTSPClient.decodePlist(body) {
                            if let vol = (dict["volume"] as? NSNumber)?.doubleValue {
                                let pct = Self.decibelsToPercent(vol)
                                self?.onSpeakerVolumeChanged?(pct)
                            }
                        }

                        let proto = lines.first?.split(separator: " ").dropFirst(2).first.map(String.init) ?? "RTSP/1.0"
                        var resp = "\(proto) 200 OK\r\nContent-Length: 0\r\nAudio-Latency: 0\r\n"
                        if let cseqLine { resp += "\(cseqLine)\r\n" }
                        resp += "\r\n"
                        if let enc = try? evHAP.encrypt(Data(resp.utf8)) {
                            try? evSock.send(enc)
                        }
                    }
                } catch AirPlay2Error.network(let msg) where msg == "timed out" {
                    continue
                } catch {
                    if self?.isStreaming == true {
                        self?.log("[\(label)] Events 通道断开: \(error.localizedDescription)")
                        self?.failSession(error)
                    }
                    return
                }
            }
        }
        return evSock
    }

    // MARK: - Realtime Loops

    private var isTimingRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return timingActive && !stopped
    }

    private func timingLoop(socket: UDPClientSocket, counterBox: TimingCounterBox) {
        while isTimingRunning {
            guard let (req, sender) = socket.receive(maxBytes: 128, timeoutSeconds: 0.2) else { continue }
            let recvNTP = clock.nowNTP()
            let sendNTP = clock.nowNTP()
            if let resp = AirPlayRTP.timingResponse(to: req, receiveNTP: recvNTP, sendNTP: sendNTP) {
                try? socket.send(resp, to: sender)
                counterBox.increment()
            }
        }
    }

    private func controlLoop(endpoint: AirPlay2Endpoint) {
        var nextSyncNanos: UInt64 = startMonotonicNanos
        var isFirst = true
        var lastSeenLatFrames: Int32 = Int32.min
        var lastSeenTrim: Int32 = Int32.min

        while isStreaming {
            let nowMono = MonotonicNTPClock.monotonicNanoseconds()
            stateLock.lock()
            let baseLat = _latencyFrames
            let trim = endpoint.isSecondary ? _rightTrimFrames : 0
            stateLock.unlock()

            let effectiveLat = baseLat &+ trim
            let paramsChanged = (baseLat != lastSeenLatFrames || trim != lastSeenTrim)

            if nowMono >= nextSyncNanos || (paramsChanged && !isFirst && nowMono >= startMonotonicNanos) {
                let effectiveMono = max(nowMono, startMonotonicNanos)
                let rtpNow = clock.rtpTimestamp(atMonotonicNanos: effectiveMono)
                let ntpNow = clock.ntp(atMonotonicNanos: nowMono)
                let syncPkt = AirPlayRTP.syncPacket(
                    first: isFirst,
                    rtpNow: rtpNow,
                    latencyFrames: effectiveLat,
                    ntpTimestamp: ntpNow
                )
                try? endpoint.controlSocket.send(syncPkt, to: endpoint.remoteControlAddr)
                isFirst = false
                lastSeenLatFrames = baseLat
                lastSeenTrim = trim
                nextSyncNanos = nowMono + 1_000_000_000
                if !endpoint.isSecondary {
                    emitTelemetry(status: isStereoPair ? "立体声低延迟串流中" : "低延迟串流中")
                }
            }

            if let (data, sender) = endpoint.controlSocket.receive(maxBytes: 256, timeoutSeconds: 0.05),
               let req = AirPlayRTP.parseRetransmitRequest(data) {
                stateLock.lock()
                endpoint.retransmitRequests += 1
                stateLock.unlock()
                for offset in 0..<req.count {
                    let targetSeq = req.lostSeq &+ offset
                    if let cached = endpoint.fetchBacklog(seq: targetSeq) {
                        let wrapped = AirPlayRTP.retransmitPacket(originalAudioPacket: cached)
                        try? endpoint.controlSocket.send(wrapped, to: sender)
                    }
                }
            }
        }
    }

    private func feedbackLoop(endpoint: AirPlay2Endpoint) {
        while isStreaming {
            Thread.sleep(forTimeInterval: 2.0)
            guard isStreaming else { return }
            let t0 = MonotonicNTPClock.monotonicNanoseconds()
            do {
                _ = try endpoint.rtsp.rtspRequest(method: "POST", uri: "/feedback", timeoutSeconds: 3.0, allowNon200: true)
                let rttMs = Double(MonotonicNTPClock.monotonicNanoseconds() - t0) / 1_000_000.0
                stateLock.lock()
                endpoint.lastFeedbackRTTMs = rttMs
                stateLock.unlock()
            } catch {
                if isStreaming {
                    log("[\(endpoint.label)] 心跳超时: \(error.localizedDescription)")
                    failSession(error)
                }
                return
            }
        }
    }

    /// Unified hardware-timed (`mach_wait_until`) audio pacer driving either 1 speaker OR both Left & Right
    /// HomePod 2 speakers with identical RTP timestamps in lockstep!
    private func audioPacingLoop(endpoints: [AirPlay2Endpoint]) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let numer = UInt64(timebase.numer)
        let denom = UInt64(timebase.denom)

        stateLock.lock()
        let baseRTP = rtpOrigin
        let baseMono = startMonotonicNanos
        stateLock.unlock()

        let stereo = endpoints.count >= 2
        var packetIndex: UInt64 = 0
        var consecutiveErrors = 0
        var localPacketsSent: UInt64 = 0
        var lastRateTick = MonotonicNTPClock.monotonicNanoseconds()
        var lastRateCount: UInt64 = 0

        while isStreaming {
            let frameOffset = packetIndex &* UInt64(Self.framesPerPacket)
            let nominalMono = baseMono &+ MonotonicNTPClock.framesToNanos(frameOffset, sampleRate: Self.sampleRate)
            let sendMono = nominalMono > Self.wifiPrefillNanos ? (nominalMono - Self.wifiPrefillNanos) : nominalMono
            let nowMono = MonotonicNTPClock.monotonicNanoseconds()

            if sendMono > nowMono {
                let waitNanos = sendMono - nowMono
                let nowMach = mach_absolute_time()
                let deltaMach = (waitNanos &* denom) / numer
                mach_wait_until(nowMach &+ deltaMach)
            } else if nowMono - sendMono > 600_000_000 {
                let behindFrames = MonotonicNTPClock.nanosToFrames(nowMono - baseMono, sampleRate: Self.sampleRate)
                packetIndex = behindFrames / UInt64(Self.framesPerPacket)
                continue
            }

            guard isStreaming else { break }

            let ts = baseRTP &+ UInt32(truncatingIfNeeded: frameOffset)
            let isFirstPkt = (packetIndex == 0)

            do {
                if stereo {
                    stateLock.lock()
                    let swap = _swapStereoChannels
                    stateLock.unlock()

                    let (leftPayload, rightPayload) = pipeline.readNextStereoPairPackets(swapChannels: swap)
                    let leftEP = endpoints[0]
                    let rightEP = endpoints[1]

                    let seqL = leftEP.baseSeq &+ UInt16(truncatingIfNeeded: packetIndex)
                    let seqR = rightEP.baseSeq &+ UInt16(truncatingIfNeeded: packetIndex)

                    let encL = try leftEP.cipher.seal(first: isFirstPkt, sequenceNumber: seqL, timestamp: ts, ssrc: leftEP.rtsp.sessionID, payload: leftPayload)
                    let encR = try rightEP.cipher.seal(first: isFirstPkt, sequenceNumber: seqR, timestamp: ts, ssrc: rightEP.rtsp.sessionID, payload: rightPayload)

                    leftEP.storeBacklog(seq: seqL, packet: encL)
                    rightEP.storeBacklog(seq: seqR, packet: encR)

                    // Send Left immediately, then stagger Right by 3.5 ms to halve instantaneous Wi-Fi burst load
                    // (both carry identical RTP timestamp `ts` so HomePod L & R stay sample-accurate!)
                    try leftEP.audioSocket.sendConnected(encL)

                    let staggerMach = (Self.stereoStaggerNanos &* denom) / numer
                    mach_wait_until(mach_absolute_time() &+ staggerMach)
                    guard isStreaming else { break }

                    try rightEP.audioSocket.sendConnected(encR)
                } else {
                    let payload = pipeline.readNextBigEndianPacket()
                    let ep = endpoints[0]
                    let seq = ep.baseSeq &+ UInt16(truncatingIfNeeded: packetIndex)
                    let enc = try ep.cipher.seal(first: isFirstPkt, sequenceNumber: seq, timestamp: ts, ssrc: ep.rtsp.sessionID, payload: payload)
                    try ep.audioSocket.sendConnected(enc)
                    ep.storeBacklog(seq: seq, packet: enc)
                }

                consecutiveErrors = 0
                localPacketsSent += 1

                if localPacketsSent % 25 == 0 {
                    let nowTick = MonotonicNTPClock.monotonicNanoseconds()
                    stateLock.lock()
                    packetsSent = localPacketsSent
                    if nowTick - lastRateTick >= 1_000_000_000 {
                        let dt = Double(nowTick - lastRateTick) / 1_000_000_000.0
                        currentPPS = Double(localPacketsSent - lastRateCount) / max(0.1, dt)
                        lastRateTick = nowTick
                        lastRateCount = localPacketsSent
                    }
                    stateLock.unlock()
                }
            } catch {
                consecutiveErrors += 1
                if consecutiveErrors > 150 {
                    failSession(error)
                    return
                }
            }

            packetIndex &+= 1
        }
    }

    // MARK: - Stop & Diagnostics

    private func failSession(_ error: Error) {
        let shouldNotify: Bool
        stateLock.lock()
        shouldNotify = running && !stopped
        running = false
        timingActive = false
        stopped = true
        stateLock.unlock()

        if shouldNotify {
            closeResources(sendTeardown: false)
            emitTelemetry(status: "连接已中断", error: error.localizedDescription)
            onDisconnect?(error)
        }
    }

    public func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        timingActive = false
        stopped = true
        stateLock.unlock()

        closeResources(sendTeardown: wasRunning)
        emitTelemetry(status: "已断开")
    }

    private func closeResources(sendTeardown: Bool) {
        stateLock.lock()
        let eps = endpoints
        endpoints = []
        stateLock.unlock()

        for ep in eps {
            ep.closeAll(sendTeardown: sendTeardown)
        }
    }

    public func snapshotTelemetry(status: String? = nil, error: String? = nil) -> StreamTelemetry {
        let pipeMetrics = pipeline.metrics
        stateLock.lock()
        let isConn = running && !stopped
        let latMs = Int(round(Double(_latencyFrames) / 44.1))
        let totalRetrans = endpoints.reduce(0 as UInt64) { $0 + $1.retransmitRequests }
        let totalTiming = endpoints.reduce(0 as UInt64) { $0 + $1.timingResponses }
        let maxRTT = endpoints.map(\.lastFeedbackRTTMs).max() ?? 0
        var t = StreamTelemetry()
        t.isConnected = isConn
        t.isStereoPairActive = isStereoPair
        t.speakerName = isStereoPair ? "\(speakerName) (立体声 2台)" : speakerName
        t.speakerHost = isStereoPair ? "\(host) + \(secondaryHost ?? "")" : host
        t.syncOffsetMs = latMs
        t.estimatedLatencyMs = max(60, 237 + latMs)
        t.packetsSent = packetsSent
        t.packetsPerSecond = currentPPS
        t.retransmitRequests = totalRetrans
        t.timingResponses = totalTiming
        t.feedbackRTTMs = maxRTT
        t.bufferedPackets = pipeMetrics.bufferedPackets
        t.droppedOverflowPackets = pipeMetrics.droppedOverflow
        t.underrunPackets = pipeMetrics.underruns
        t.inputSampleRate = pipeMetrics.inputRate
        t.audioLevelLinear = pipeMetrics.level
        t.statusMessage = status ?? (isConn ? (isStereoPair ? "立体声低延迟串流中" : "低延迟串流中") : "未连接")
        t.lastError = error
        t.updatedAt = Date().timeIntervalSince1970
        stateLock.unlock()
        return t
    }

    private func emitTelemetry(status: String, error: String? = nil) {
        let snap = snapshotTelemetry(status: status, error: error)
        onTelemetry?(snap)
    }

    private func log(_ msg: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        onLog?("[\(fmt.string(from: Date()))] \(msg)")
    }

    private func spawnThread(name: String, qos: QualityOfService, _ block: @escaping () -> Void) {
        let t = Thread(block: block)
        t.name = name
        t.qualityOfService = qos
        t.start()
    }

    public static func percentToDecibels(_ percent: Double) -> Double {
        let p = max(0.0, min(100.0, percent))
        if p <= 0.5 { return -144.0 }
        return -30.0 + (p / 100.0) * 30.0
    }

    public static func decibelsToPercent(_ db: Double) -> Double {
        if db <= -140.0 { return 0.0 }
        return max(0.0, min(100.0, ((db + 30.0) / 30.0) * 100.0))
    }
}
