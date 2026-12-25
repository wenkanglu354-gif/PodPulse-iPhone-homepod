import ReplayKit
import SwiftUI

/// Holds a live `RPSystemBroadcastPickerView` instance so a full-width SwiftUI button can reliably
/// open iOS's native ReplayKit Broadcast sheet pinned to `PodPulseBroadcast`.
public final class BroadcastTriggerController: ObservableObject {
    weak var pickerView: RPSystemBroadcastPickerView?

    public init() {}

    public func triggerBroadcastSheet() {
        guard let picker = pickerView else { return }
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.sendActions(for: .allTouchEvents)
                button.sendActions(for: .touchUpInside)
                return
            }
        }
    }
}

/// Native `RPSystemBroadcastPickerView` wrapper that stays visible and properly sized (never shrinks to 0x0).
public struct SystemBroadcastPickerRepresentable: UIViewRepresentable {
    public let preferredExtensionBundleID: String
    public let showsMicrophoneButton: Bool
    public let controller: BroadcastTriggerController

    public init(
        preferredExtensionBundleID: String,
        showsMicrophoneButton: Bool = false,
        controller: BroadcastTriggerController
    ) {
        self.preferredExtensionBundleID = preferredExtensionBundleID
        self.showsMicrophoneButton = showsMicrophoneButton
        self.controller = controller
    }

    public func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = preferredExtensionBundleID
        picker.showsMicrophoneButton = showsMicrophoneButton
        picker.tintColor = .white
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.tintColor = .white
                button.imageView?.tintColor = .white
            }
        }
        controller.pickerView = picker
        return picker
    }

    public func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtensionBundleID
        uiView.showsMicrophoneButton = showsMicrophoneButton
        controller.pickerView = uiView
    }
}
