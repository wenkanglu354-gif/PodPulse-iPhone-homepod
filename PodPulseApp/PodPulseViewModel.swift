import AVFoundation
import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor
public final class PodPulseViewModel: ObservableObject {
    @Published public var discovery = AirPlay2Discovery()
    @Published public var phoneMute = PhoneMuteController()

    @Published public var selectedSpeaker: AirPlaySpeaker?
    @Published public var selectedStereoPair: AirPlayStereoPair?
    @Published public var manualSpeakers: [AirPlaySpeaker] = []
    @Published public var selectedPreset: LatencyPreset = .gaming
    @Published public var customSyncOffsetMs: Double = Double(LatencyPreset.gaming.syncOffsetMs)
    @Published public var volumePercent: Double = 45.0
    @Published public var airPlayPin: String = "3939"
    @Published public var mutePhoneOnBroadcast: Bool = true
    @Published public var swapStereoChannels: Bool = false
    @Published public var rightChannelTrimMs: Double = 0

    @Published public var isBroadcastRunning: Bool = false
    @Published public var testingChannel: String? = nil
    @Published public var telemetry: StreamTelemetry = StreamTelemetry()
    @Published public var logs: [String] = []
    @Published public var toastMessage: String? = nil

    private let store = SharedBridgeStore()
    private var bridgeServer: LocalConfigBridgeServer?
    private var cancellables: Set<AnyCancellable> = []
    private var broadcastWatchdogTimer: Timer?
    private var userManuallyPickedSingle: Bool = false
    private var toastTask: Task<Void, Never>?
    private var testToneNonce: Int = 0
    private var testToneChannel: String = ""
    private var quickTestSender: AirPlay2Sender?

    public var isStereoPairSelected: Bool { selectedStereoPair != nil }

    public var activeTargetTitle: String {
        if let pair = selectedStereoPair {
            return pair.name
        }
        return selectedSpeaker?.name ?? "正在寻找 HomePod 2"
    }

    public var activeTargetSubtitle: String {
        if let pair = selectedStereoPair {
            return "立体声对 · \(pair.left.name) + \(pair.right.name)"
        }
        if let spk = selectedSpeaker {
            return "\(spk.friendlyModel) · \(spk.host)"
        }
        return "请确保 iPhone 与 HomePod 在同一 Wi-Fi"
    }

    public var hasTargetSelected: Bool {
        selectedStereoPair != nil || selectedSpeaker != nil
    }

    public var allSpeakers: [AirPlaySpeaker] {
        var combined = discovery.speakers
        for m in manualSpeakers where !combined.contains(where: { $0.id == m.id }) {
            combined.append(m)
        }
        return combined
    }

    public var estimatedLatencyMs: Int {
        max(60, 237 + Int(round(customSyncOffsetMs)))
    }

    public init() {
        let saved = store.loadSettings()
        if saved.isStereoPairMode, !saved.speakerHost.isEmpty, !saved.rightSpeakerHost.isEmpty {
            let left = AirPlaySpeaker(name: saved.speakerName, host: saved.speakerHost, port: saved.speakerPort, stereoChannel: 1, isManual: true)
            let right = AirPlaySpeaker(name: saved.rightSpeakerName, host: saved.rightSpeakerHost, port: saved.rightSpeakerPort, stereoChannel: 2, isManual: true)
            self.selectedStereoPair = AirPlayStereoPair(name: Self.cleanPairDisplayName(saved.speakerName), groupID: "saved", left: left, right: right)
        } else if !saved.speakerHost.isEmpty {
            let speaker = AirPlaySpeaker(
                name: saved.speakerName.isEmpty ? saved.speakerHost : saved.speakerName,
                host: saved.speakerHost,
                port: saved.speakerPort,
                isManual: true
            )
            self.selectedSpeaker = speaker
            self.manualSpeakers = [speaker]
        }

        // Clamp saved offset into streamlined low-latency range
        let initialOffset = max(-165, min(250, saved.syncOffsetMs))
        self.customSyncOffsetMs = Double(initialOffset)
        self.selectedPreset = Self.matchingPreset(forOffsetMs: initialOffset)
        self.volumePercent = saved.volumePercent
        self.airPlayPin = saved.pin
        self.mutePhoneOnBroadcast = saved.mutePhoneOnBroadcast
        self.swapStereoChannels = saved.swapStereoChannels
        self.rightChannelTrimMs = Double(saved.rightChannelTrimMs)

        discovery.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.autoSelectHomePodIfNeeded()
            }
            .store(in: &cancellables)

        phoneMute.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        startLocalBridgeServer()
        discovery.startScanning()
        appendLog("PodPulse 已就绪，正在扫描局域网 HomePod 2...")
    }

    deinit {
        bridgeServer?.stop()
    }

    private func startLocalBridgeServer() {
        let server = LocalConfigBridgeServer(
            settingsProvider: { [weak self] in
                guard let self else { return SharedStreamSettings() }
                return self.store.loadSettings()
            },
            onTelemetry: { [weak self] remoteStats in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let wasActive = self.isBroadcastRunning
                    if remoteStats.isBroadcastActive {
                        self.isBroadcastRunning = true
                        self.telemetry = remoteStats
                        if !wasActive {
                            self.appendLog("低延迟全局音频已启动 (\(remoteStats.speakerName))")
                            self.phoneMute.mutePhoneSpeaker()
                        }
                    } else if wasActive {
                        self.isBroadcastRunning = false
                        self.telemetry = remoteStats
                        self.appendLog("低延迟全局音频已停止")
                        if self.phoneMute.isPhoneMuted {
                            self.phoneMute.restorePhoneSpeaker()
                        }
                    }
                }
            }
        )
        server.start()
        self.bridgeServer = server

        broadcastWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isBroadcastRunning else { return }
                let age = Date().timeIntervalSince1970 - self.telemetry.updatedAt
                if age > 4.5 {
                    self.isBroadcastRunning = false
                    if self.phoneMute.isPhoneMuted {
                        self.phoneMute.restorePhoneSpeaker()
                    }
                }
            }
        }
    }

    private func autoSelectHomePodIfNeeded() {
        if !userManuallyPickedSingle, let pair = discovery.stereoPairs.first {
            if selectedStereoPair?.id != pair.id {
                selectStereoPair(pair, silent: true)
            }
            return
        }
        guard selectedStereoPair == nil, selectedSpeaker == nil, let first = discovery.speakers.first else { return }
        selectSpeaker(first, manualPick: false)
    }

    public func selectStereoPair(_ pair: AirPlayStereoPair, silent: Bool = false) {
        userManuallyPickedSingle = false
        selectedStereoPair = pair
        selectedSpeaker = nil
        persistSettings()
        if !silent {
            haptic(.light)
            if isBroadcastRunning {
                showToast("已切换为立体声对，重新开启投射即可生效")
            }
        }
        appendLog("已选择立体声对: \(pair.name) [左: \(pair.left.host), 右: \(pair.right.host)]")
    }

    public func selectSpeaker(_ speaker: AirPlaySpeaker, manualPick: Bool = true) {
        if manualPick {
            userManuallyPickedSingle = true
            haptic(.light)
        }
        selectedStereoPair = nil
        selectedSpeaker = speaker
        persistSettings()
        if manualPick && isBroadcastRunning {
            showToast("已切换目标扬声器，重新开启投射即可生效")
        }
        appendLog("已选择单台扬声器: \(speaker.name) (\(speaker.host))")
    }

    public func addManualSpeaker(name: String, host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "HomePod (\(trimmedHost))" : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let speaker = AirPlaySpeaker(name: displayName, host: trimmedHost, port: port, isManual: true)
        manualSpeakers.removeAll { $0.id == speaker.id }
        manualSpeakers.insert(speaker, at: 0)
        selectSpeaker(speaker)
    }

    public func applyPreset(_ preset: LatencyPreset) {
        haptic(.light)
        selectedPreset = preset
        customSyncOffsetMs = Double(preset.syncOffsetMs)
        persistSettings()
        appendLog("切换延迟档位: \(preset.title) (偏移 \(preset.syncOffsetMs) ms)")
    }

    public func applyCustomSyncOffset(_ ms: Double) {
        let rounded = Int(round(ms))
        customSyncOffsetMs = Double(rounded)
        selectedPreset = Self.matchingPreset(forOffsetMs: rounded)
        persistSettings()
    }

    public func applyVolume(_ percent: Double) {
        volumePercent = percent
        persistSettings()
    }

    public func setMutePhoneDuringBroadcast(_ enabled: Bool) {
        haptic(.light)
        mutePhoneOnBroadcast = enabled
        persistSettings()
        if isBroadcastRunning {
            if enabled {
                phoneMute.mutePhoneSpeaker()
            } else {
                phoneMute.restorePhoneSpeaker()
            }
        }
    }

    public func toggleSwapStereoChannels() {
        haptic(.light)
        swapStereoChannels.toggle()
        persistSettings()
        showToast(swapStereoChannels ? "已互换左右声道" : "已恢复默认声道")
    }

    public func applyRightChannelTrim(_ ms: Double) {
        rightChannelTrimMs = Double(Int(round(ms)))
        persistSettings()
    }

    /// Plays a pleasant double-chime strictly on the currently-assigned Left ("L") or Right ("R") HomePod 2
    /// so the user can immediately identify which physical speaker is Left vs Right (works both idle and mid-stream!).
    public func testStereoChannel(_ side: String) {
        guard let pair = selectedStereoPair else { return }
        haptic(.medium)

        // Determine which physical HomePod 2 corresponds to the requested side ("L" or "R")
        let targetSpeaker: AirPlaySpeaker
        if side == "L" {
            targetSpeaker = swapStereoChannels ? pair.right : pair.left
        } else {
            targetSpeaker = swapStereoChannels ? pair.left : pair.right
        }
        let sideLabel = side == "L" ? "左侧" : "右侧"

        if isBroadcastRunning {
            // Inject directly into the live Stereo Pair stream (zero interruption!)
            testToneNonce += 1
            testToneChannel = side
            persistSettings()
            testingChannel = side
            showToast("\(sideLabel)音箱（\(targetSpeaker.name)）正在发声")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                if self?.testingChannel == side {
                    self?.testingChannel = nil
                }
            }
            return
        }

        // Idle mode: connect briefly to ONLY the target HomePod 2, chime, and cleanly disconnect
        quickTestSender?.stop()
        quickTestSender = nil
        testingChannel = side
        showToast("正在测试\(sideLabel)音箱（\(targetSpeaker.name)）...")

        let testPipe = LowLatencyAudioPipeline(maxBufferedPackets: 12)
        let vol = max(35.0, volumePercent) // ensure audible chime even if slider is low
        let pinCode = airPlayPin
        let engine = AirPlay2Sender(
            host: targetSpeaker.host,
            port: targetSpeaker.port,
            speakerName: targetSpeaker.name,
            pin: pinCode,
            initialSyncOffsetMs: 0,
            initialVolumePercent: vol,
            pipeline: testPipe
        )
        quickTestSender = engine

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try engine.connectAndStart()
                Thread.sleep(forTimeInterval: 0.25)
                // Full stereo chime directly to ONLY the selected Left or Right speaker
                testPipe.triggerTestSound(.tone440)
                Thread.sleep(forTimeInterval: 1.05)
                engine.stop()
                DispatchQueue.main.async {
                    if self?.quickTestSender === engine {
                        self?.quickTestSender = nil
                    }
                    if self?.testingChannel == side {
                        self?.testingChannel = nil
                    }
                }
            } catch {
                engine.stop()
                DispatchQueue.main.async {
                    if self?.quickTestSender === engine {
                        self?.quickTestSender = nil
                    }
                    if self?.testingChannel == side {
                        self?.testingChannel = nil
                    }
                    self?.showToast("\(sideLabel)试音失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func prepareForGlobalBroadcast() {
        quickTestSender?.stop()
        quickTestSender = nil
        testingChannel = nil
        haptic(.medium)
        persistSettings()
        if !isBroadcastRunning {
            phoneMute.mutePhoneSpeaker()
        }
    }

    public func persistSettings() {
        var s = SharedStreamSettings()
        if let pair = selectedStereoPair {
            s.isStereoPairMode = true
            s.speakerHost = pair.left.host
            s.speakerPort = pair.left.port
            s.speakerName = pair.left.name
            s.rightSpeakerHost = pair.right.host
            s.rightSpeakerPort = pair.right.port
            s.rightSpeakerName = pair.right.name
        } else {
            s.isStereoPairMode = false
            s.speakerHost = selectedSpeaker?.host ?? ""
            s.speakerPort = selectedSpeaker?.port ?? 7000
            s.speakerName = selectedSpeaker?.name ?? ""
            s.rightSpeakerHost = ""
            s.rightSpeakerPort = 7000
            s.rightSpeakerName = ""
        }
        s.swapStereoChannels = swapStereoChannels
        s.rightChannelTrimMs = Int(round(rightChannelTrimMs))
        s.testToneNonce = testToneNonce
        s.testToneChannel = testToneChannel
        let roundedOffset = Int(round(customSyncOffsetMs))
        s.syncOffsetMs = roundedOffset
        s.maxRingPackets = roundedOffset <= -70 ? 12 : (roundedOffset <= 10 ? 16 : 20)
        s.volumePercent = volumePercent
        s.pin = airPlayPin.isEmpty ? "3939" : airPlayPin
        s.includeMicrophoneInBroadcast = false
        s.mutePhoneOnBroadcast = mutePhoneOnBroadcast
        store.saveSettings(s)
    }

    public func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = text
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }

    public func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    public func appendLog(_ text: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        logs.append("[\(fmt.string(from: Date()))] \(text)")
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
    }

    public func copyLogsToClipboard() {
        UIPasteboard.general.string = logs.joined(separator: "\n")
        showToast("已复制运行日志")
    }

    private static func cleanPairDisplayName(_ raw: String) -> String {
        if let range = raw.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) {
            return String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return raw.isEmpty ? "HomePod 立体声对" : raw
    }

    private static func matchingPreset(forOffsetMs ms: Int) -> LatencyPreset {
        let primary: [LatencyPreset] = [.extreme, .gaming, .balanced]
        return primary.min(by: { abs($0.syncOffsetMs - ms) < abs($1.syncOffsetMs - ms) }) ?? .gaming
    }
}
