import AVFoundation
import LumaCore
import Combine
import ScreenCaptureKit

struct RecordingMicrophone: Identifiable, Equatable {
    let id: String
    let name: String

    // Discovery only. Opening settings must never start an input or request permission.
    static func devices() -> [Self] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
            mediaType: .audio, position: .unspecified).devices
            .filter { $0.isConnected }
            .map { Self(id: $0.uniqueID, name: $0.localizedName) }
    }

    static var changes: some Publisher<Void, Never> {
        NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .map { _ in () }
            .receive(on: RunLoop.main)
    }

    static func device(_ id: String?) -> AVCaptureDevice? {
        let input: AVCaptureDevice?
        if let id {
            input = AVCaptureDevice(uniqueID: id)
        } else {
            input = AVCaptureDevice.default(for: .audio)
        }
        guard let input, input.isConnected, input.hasMediaType(.audio), id == nil || input.uniqueID == id else { return nil }
        return input
    }

    static func inputID(_ id: String?) -> String? { device(id)?.uniqueID }

    @discardableResult
    static func validate(_ id: String?, lookup: (String?) -> String? = inputID) throws -> String {
        guard let current = lookup(id), id == nil || id == current else {
            throw CaptureError.unavailable(id == nil ? L10n.text("找不到麦克风，请连接设备或更改录制声音。") :
                L10n.text("所选麦克风已断开，请重新连接，或在「设置 → 录制」中选择其他麦克风。"))
        }
        return current
    }
}

extension RecordingOptions {
    // A new recording needs the requested input. On resume or hot-plug we keep
    // the existing video running while the selected microphone is unavailable.
    func microphoneInput(required: Bool, lookup: (String?) -> String? = RecordingMicrophone.inputID) throws -> String? {
        guard sound.micEnabled else { return nil }
        if required { return try RecordingMicrophone.validate(microphoneID, lookup: lookup) }
        return try? RecordingMicrophone.validate(microphoneID, lookup: lookup)
    }

    @available(macOS 15, *)
    func configureMicrophone(on config: SCStreamConfiguration, available: Bool) {
        config.captureMicrophone = sound.micEnabled && available
        // Keep the requested ID even when disabled. Only nil opts in to system routing.
        config.microphoneCaptureDeviceID = sound.micEnabled ? microphoneID : nil
    }
}
