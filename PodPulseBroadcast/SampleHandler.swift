import CoreMedia
import Foundation
import ReplayKit

/// ReplayKit Broadcast Upload Extension (`PodPulseBroadcast`).
/// Captures system-wide iPhone app audio (`.audioApp`) and streams directly to either a single HomePod 2
/// OR a synchronized Dual-HomePod 2 Stereo Pair (Left + Right phase-locked on one shared NTP/RTP clock!).
final class SampleHandler: RPBroadcastSampleHandler {
    private let pipeline = LowLatencyAudioPipeline(maxBufferedPackets: 16)
    private var sender: AirPlay2Sender?
    private let store = SharedBridgeStore()
    private var includeMicrophone = false
    private var activeSettings = SharedStreamSettings()
    private var configPollTimer: DispatchSourceTimer?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        var settings = LocalConfigBridgeServer.fetchSettingsFromMainApp() ?? store.loadSettings()

        // Cold-start fallback: auto-discover a HomePod Stereo Pair first, otherwise first single HomePod
        if settings.speakerHost.isEmpty {
            let discovered = Self.quickDiscoverTarget(timeoutSeconds: 2.8)
            if let pair = discovered.pair {
                settings.isStereoPairMode = true
                settings.speakerHost = pair.left.host
                settings.speakerPort = pair.left.port
                settings.speakerName = pair.left.name
                settings.rightSpeakerHost = pair.right.host
                settings.rightSpeakerPort = pair.right.port
                settings.rightSpeakerName = pair.right.name
            } else if let single = discovered.single {
                settings.isStereoPairMode = false
                settings.speakerHost = single.host
                settings.speakerPort = single.port
                settings.speakerName = single.name
            }
        }

        guard !settings.speakerHost.isEmpty else {
            let err = NSError(
                domain: "com.podpulse.broadcast",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "未找到 HomePod 2，请先打开 PodPulse 主 App 选择立体声对或扬声器后再开启投射。"]
            )
            finishBroadcastWithError(err)
            return
        }

        activeSettings = settings
        includeMicrophone = settings.includeMicrophoneInBroadcast
        pipeline.maxBufferedPackets = settings.maxRingPackets
        pipeline.reset()

        let engine = AirPlay2Sender(
            host: settings.speakerHost,
            port: settings.speakerPort,
            speakerName: settings.speakerName.isEmpty ? "HomePod 2" : settings.speakerName,
            secondaryHost: settings.isStereoPairMode ? settings.rightSpeakerHost : nil,
            secondaryPort: settings.rightSpeakerPort,
            secondaryName: settings.rightSpeakerName,
            pin: settings.pin,
            initialSyncOffsetMs: settings.syncOffsetMs,
            initialVolumePercent: settings.volumePercent,
            swapStereoChannels: settings.swapStereoChannels,
            rightChannelTrimMs: settings.rightChannelTrimMs,
            pipeline: pipeline
        )
        engine.onTelemetry = { [weak self] stats in
            var copy = stats
            copy.isBroadcastActive = true
            self?.store.saveTelemetry(copy)
            LocalConfigBridgeServer.pushTelemetryToMainApp(copy)
        }
        engine.onDisconnect = { [weak self] err in
            if let err {
                self?.finishBroadcastWithError(err)
            }
        }
        self.sender = engine

        do {
            try engine.connectAndStart()
            startLiveSettingsSync()
        } catch {
            engine.stop()
            self.sender = nil
            finishBroadcastWithError(error)
        }
    }

    override func broadcastPaused() {
        pipeline.reset()
    }

    override func broadcastResumed() {
        pipeline.reset()
    }

    override func broadcastFinished() {
        configPollTimer?.cancel()
        configPollTimer = nil
        if let engine = sender {
            var finalStats = engine.snapshotTelemetry(status: "全局投射已结束")
            finalStats.isBroadcastActive = false
            finalStats.isConnected = false
            store.saveTelemetry(finalStats)
            LocalConfigBridgeServer.pushTelemetryToMainApp(finalStats)
            engine.stop()
        }
        sender = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .audioApp:
            pipeline.ingest(sampleBuffer: sampleBuffer)
        case .audioMic:
            if includeMicrophone {
                pipeline.ingest(sampleBuffer: sampleBuffer)
            }
        case .video:
            break
        @unknown default:
            break
        }
    }

    private func startLiveSettingsSync() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.3, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self, let engine = self.sender, engine.isStreaming else { return }
            guard let latest = LocalConfigBridgeServer.fetchSettingsFromMainApp(timeoutMs: 80) else { return }

            if latest.syncOffsetMs != self.activeSettings.syncOffsetMs {
                self.activeSettings.syncOffsetMs = latest.syncOffsetMs
                self.pipeline.maxBufferedPackets = latest.maxRingPackets
                engine.updateSyncOffset(ms: latest.syncOffsetMs)
            }
            if abs(latest.volumePercent - self.activeSettings.volumePercent) >= 1.0 {
                self.activeSettings.volumePercent = latest.volumePercent
                engine.setVolume(percent: latest.volumePercent)
            }
            if latest.swapStereoChannels != self.activeSettings.swapStereoChannels {
                self.activeSettings.swapStereoChannels = latest.swapStereoChannels
                engine.updateSwapStereoChannels(latest.swapStereoChannels)
            }
            if latest.rightChannelTrimMs != self.activeSettings.rightChannelTrimMs {
                self.activeSettings.rightChannelTrimMs = latest.rightChannelTrimMs
                engine.updateRightChannelTrim(ms: latest.rightChannelTrimMs)
            }
            if latest.testToneNonce != self.activeSettings.testToneNonce && latest.testToneNonce > 0 {
                self.activeSettings.testToneNonce = latest.testToneNonce
                self.activeSettings.testToneChannel = latest.testToneChannel
                let sound: LowLatencyAudioPipeline.TestSound = (latest.testToneChannel == "R") ? .rightOnlyTone : .leftOnlyTone
                self.pipeline.triggerTestSound(sound)
            }
            self.includeMicrophone = latest.includeMicrophoneInBroadcast
        }
        timer.resume()
        configPollTimer = timer
    }

    private static func quickDiscoverTarget(timeoutSeconds: TimeInterval) -> (pair: AirPlayStereoPair?, single: AirPlaySpeaker?) {
        let discovery = AirPlay2Discovery()
        discovery.startScanning()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let pair = discovery.stereoPairs.first {
                discovery.stopScanning()
                return (pair, nil)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        let pair = discovery.stereoPairs.first
        let single = discovery.speakers.first
        discovery.stopScanning()
        return (pair, single)
    }
}
