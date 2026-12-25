import AVFoundation
import MediaPlayer
import SwiftUI

/// Controls iPhone's hardware speaker output volume via a hidden `MPVolumeView` slider so that
/// during ReplayKit Global Broadcast, the iPhone speaker is silenced automatically while
/// ReplayKit `.audioApp` continues capturing 100% full-level system audio for HomePod 2!
@MainActor
public final class PhoneMuteController: ObservableObject {
    @Published public private(set) var isPhoneMuted: Bool = false
    private var savedVolume: Float?
    private weak var volumeSlider: UISlider?

    public init() {}

    func attach(volumeView: MPVolumeView) {
        for subview in volumeView.subviews {
            if let slider = subview as? UISlider {
                self.volumeSlider = slider
                return
            }
        }
    }

    public func mutePhoneSpeaker() {
        let current = AVAudioSession.sharedInstance().outputVolume
        if current > 0.01 && savedVolume == nil {
            savedVolume = current
        }
        setSystemVolume(0.0)
        isPhoneMuted = true
    }

    public func restorePhoneSpeaker() {
        let target = savedVolume ?? 0.45
        savedVolume = nil
        setSystemVolume(target)
        isPhoneMuted = false
    }

    public func toggleMute() {
        if isPhoneMuted {
            restorePhoneSpeaker()
        } else {
            mutePhoneSpeaker()
        }
    }

    private func setSystemVolume(_ value: Float) {
        let clamped = max(0.0, min(1.0, value))
        if let slider = volumeSlider {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                slider.value = clamped
                slider.sendActions(for: .valueChanged)
            }
        }
    }
}

/// Invisible mounted `MPVolumeView` required by iOS to programmatically adjust device speaker volume.
public struct HiddenVolumeBridgeView: UIViewRepresentable {
    public let controller: PhoneMuteController

    public func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 40))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        Task { @MainActor in
            controller.attach(volumeView: view)
        }
        return view
    }

    public func updateUIView(_ uiView: MPVolumeView, context: Context) {
        Task { @MainActor in
            controller.attach(volumeView: uiView)
        }
    }
}
