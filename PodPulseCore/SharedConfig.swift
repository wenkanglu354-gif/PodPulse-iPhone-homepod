import Foundation
import Darwin

/// Pre-tuned latency profiles verified on HomePod / tvOS receivers.
/// Baseline internal pipeline latency on HomePod when sync `latencyFrames == 0` is ~237 ms.
/// Negative `latencyFrames` moves the HomePod DAC playout anchor earlier (verified clean down to -165 ms).
public enum LatencyPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case extreme = "extreme"
    case gaming = "gaming"
    case balanced = "balanced"
    case stable = "stable"
    case nativeComparison = "native"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .extreme: return "极致低延迟"
        case .gaming: return "游戏 / 影音"
        case .balanced: return "均衡流畅"
        case .stable: return "抗抖动稳定"
        case .nativeComparison: return "原生对照"
        }
    }

    public var subtitle: String {
        switch self {
        case .extreme: return "约 147 ms · 强 5GHz 信号"
        case .gaming: return "约 207 ms · 双机立体声丝滑推荐"
        case .balanced: return "约 297 ms · 复杂 Wi-Fi 零卡顿"
        case .stable: return "约 417 ms · 弱网抗抖动"
        case .nativeComparison: return "约 1740 ms · 模拟原生延迟"
        }
    }

    public var icon: String {
        switch self {
        case .extreme: return "bolt.fill"
        case .gaming: return "gamecontroller.fill"
        case .balanced: return "waveform"
        case .stable: return "shield.checkered"
        case .nativeComparison: return "tortoise.fill"
        }
    }

    public var syncOffsetMs: Int {
        switch self {
        case .extreme: return -90
        case .gaming: return -30
        case .balanced: return 60
        case .stable: return 180
        case .nativeComparison: return 1500
        }
    }

    public var estimatedEndToEndMs: Int {
        max(60, 237 + syncOffsetMs)
    }

    public var maxRingPackets: Int {
        switch self {
        case .extreme: return 12
        case .gaming: return 16
        case .balanced: return 20
        case .stable: return 24
        case .nativeComparison: return 26
        }
    }
}

public struct AirPlaySpeaker: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(host):\(port)" }
    public let name: String
    public let host: String
    public let port: UInt16
    public let modelIdentifier: String
    public let deviceID: String
    public let isStereoPairMember: Bool
    public let groupID: String
    public let groupName: String
    /// AirPlay TXT `c` field: 1 = Left, 2 = Right, 0 = unspecified.
    public let stereoChannel: Int
    public let isManual: Bool

    public init(
        name: String,
        host: String,
        port: UInt16 = 7000,
        modelIdentifier: String = "",
        deviceID: String = "",
        isStereoPairMember: Bool = false,
        groupID: String = "",
        groupName: String = "",
        stereoChannel: Int = 0,
        isManual: Bool = false
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.modelIdentifier = modelIdentifier
        self.deviceID = deviceID
        self.isStereoPairMember = isStereoPairMember
        self.groupID = groupID
        self.groupName = groupName
        self.stereoChannel = stereoChannel
        self.isManual = isManual
    }

    public var friendlyModel: String {
        switch modelIdentifier {
        case "AudioAccessory6,1": return "HomePod (第 2 代)"
        case "AudioAccessory5,1": return "HomePod mini"
        case "AudioAccessory1,1", "AudioAccessory1,2": return "HomePod (第 1 代)"
        case let m where m.hasPrefix("AppleTV"): return "Apple TV (\(m))"
        case "": return isManual ? "手动添加设备" : "AirPlay 2 扬声器"
        default: return modelIdentifier
        }
    }

    public var channelBadge: String? {
        switch stereoChannel {
        case 1: return "左声道"
        case 2: return "右声道"
        default: return nil
        }
    }

    public var isHomePod2: Bool { modelIdentifier == "AudioAccessory6,1" }
    public var isHomePod: Bool { modelIdentifier.hasPrefix("AudioAccessory") }
}

/// Auto-detected or user-paired HomePod Stereo Pair (Left + Right synchronized over one shared NTP/RTP clock).
public struct AirPlayStereoPair: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "pair:\(left.id)+\(right.id)" }
    public let name: String
    public let groupID: String
    public let left: AirPlaySpeaker
    public let right: AirPlaySpeaker

    public init(name: String, groupID: String, left: AirPlaySpeaker, right: AirPlaySpeaker) {
        self.name = name
        self.groupID = groupID
        self.left = left
        self.right = right
    }
}

public struct StreamTelemetry: Codable, Sendable {
    public var isConnected: Bool = false
    public var isBroadcastActive: Bool = false
    public var isStereoPairActive: Bool = false
    public var speakerName: String = ""
    public var speakerHost: String = ""
    public var estimatedLatencyMs: Int = 177
    public var syncOffsetMs: Int = -60
    public var packetsSent: UInt64 = 0
    public var packetsPerSecond: Double = 0
    public var retransmitRequests: UInt64 = 0
    public var timingResponses: UInt64 = 0
    public var feedbackRTTMs: Double = 0
    public var bufferedPackets: Int = 0
    public var droppedOverflowPackets: UInt64 = 0
    public var underrunPackets: UInt64 = 0
    public var inputSampleRate: Double = 44100
    public var audioLevelLinear: Float = 0
    public var statusMessage: String = "未连接"
    public var lastError: String? = nil
    public var updatedAt: TimeInterval = 0

    public init() {}
}

public struct SharedStreamSettings: Codable, Sendable {
    public var speakerHost: String = ""
    public var speakerPort: UInt16 = 7000
    public var speakerName: String = ""

    // Stereo Pair (Dual HomePod 2 synchronized Left + Right)
    public var isStereoPairMode: Bool = false
    public var rightSpeakerHost: String = ""
    public var rightSpeakerPort: UInt16 = 7000
    public var rightSpeakerName: String = ""
    public var swapStereoChannels: Bool = false
    public var rightChannelTrimMs: Int = 0
    public var testToneNonce: Int = 0
    public var testToneChannel: String = ""

    public var syncOffsetMs: Int = LatencyPreset.gaming.syncOffsetMs
    public var maxRingPackets: Int = LatencyPreset.gaming.maxRingPackets
    public var volumePercent: Double = 45.0
    public var pin: String = "3939"
    public var includeMicrophoneInBroadcast: Bool = false
    public var mutePhoneOnBroadcast: Bool = true

    public init() {}

    public var latencyFrames: Int32 {
        let clampedMs = max(-165, min(1500, syncOffsetMs))
        return Int32(Double(clampedMs) * 44.1)
    }

    public var estimatedEndToEndMs: Int {
        max(60, 237 + max(-165, min(1500, syncOffsetMs)))
    }
}

/// Persists settings locally + mirrors via localhost JSON bridge (127.0.0.1:49210)
/// so ReplayKit Broadcast Extension works reliably even with free Personal Team signing (no App Group required).
public final class SharedBridgeStore {
    public static let appGroupID = "group.com.podpulse.shared"
    public static let localBridgePort: UInt16 = 49210
    private static let settingsKey = "podpulse.shared.settings.v2"
    private static let telemetryKey = "podpulse.shared.telemetry.v2"

    private let defaults: UserDefaults

    public init() {
        if let group = UserDefaults(suiteName: Self.appGroupID) {
            self.defaults = group
        } else {
            self.defaults = .standard
        }
    }

    public func saveSettings(_ settings: SharedStreamSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.settingsKey)
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    public func loadSettings() -> SharedStreamSettings {
        if let data = defaults.data(forKey: Self.settingsKey) ?? UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(SharedStreamSettings.self, from: data) {
            return decoded
        }
        return SharedStreamSettings()
    }

    public func saveTelemetry(_ telemetry: StreamTelemetry) {
        if let data = try? JSONEncoder().encode(telemetry) {
            defaults.set(data, forKey: Self.telemetryKey)
        }
    }

    public func loadTelemetry() -> StreamTelemetry {
        if let data = defaults.data(forKey: Self.telemetryKey),
           let decoded = try? JSONDecoder().decode(StreamTelemetry.self, from: data) {
            return decoded
        }
        return StreamTelemetry()
    }
}

/// Tiny zero-dependency localhost UDP config/telemetry server run by the main app
/// so the ReplayKit Broadcast Extension can fetch current HomePod config & push live stats without App Group entitlement.
public final class LocalConfigBridgeServer {
    private var sock: Int32 = -1
    private var running = false
    private let lock = NSLock()
    private var settingsProvider: () -> SharedStreamSettings
    private var onTelemetry: (StreamTelemetry) -> Void

    public init(
        settingsProvider: @escaping () -> SharedStreamSettings,
        onTelemetry: @escaping (StreamTelemetry) -> Void
    ) {
        self.settingsProvider = settingsProvider
        self.onTelemetry = onTelemetry
    }

    deinit { stop() }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { lock.unlock(); return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = SharedBridgeStore.localBridgePort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else {
            Darwin.close(fd)
            lock.unlock()
            return
        }

        sock = fd
        running = true
        lock.unlock()

        Thread.detachNewThread { [weak self] in
            self?.serveLoop(fd: fd)
        }
    }

    private func serveLoop(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while isRunning() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, 250)
            guard pr > 0 else { continue }

            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &peerLen)
                }
            }
            guard n > 0 else { continue }
            let req = Data(buf[0..<n])
            if req == Data("GET_CONFIG".utf8) {
                let settings = settingsProvider()
                if let payload = try? JSONEncoder().encode(settings) {
                    payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        _ = withUnsafePointer(to: &peer) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.sendto(fd, base, payload.count, 0, $0, peerLen)
                            }
                        }
                    }
                }
            } else if req.starts(with: Data("STATS:".utf8)) {
                let json = req.dropFirst(6)
                if let stats = try? JSONDecoder().decode(StreamTelemetry.self, from: Data(json)) {
                    onTelemetry(stats)
                }
            }
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func stop() {
        lock.lock()
        running = false
        let current = sock
        sock = -1
        lock.unlock()
        if current >= 0 { Darwin.close(current) }
    }

    public static func fetchSettingsFromMainApp(timeoutMs: Int32 = 300) -> SharedStreamSettings? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = SharedBridgeStore.localBridgePort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let req = Data("GET_CONFIG".utf8)
        let sent = req.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, base, req.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent > 0 else { return nil }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return try? JSONDecoder().decode(SharedStreamSettings.self, from: Data(buf[0..<n]))
    }

    public static func pushTelemetryToMainApp(_ telemetry: StreamTelemetry) {
        guard let json = try? JSONEncoder().encode(telemetry) else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = SharedBridgeStore.localBridgePort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        var msg = Data("STATS:".utf8)
        msg.append(json)
        msg.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, base, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
