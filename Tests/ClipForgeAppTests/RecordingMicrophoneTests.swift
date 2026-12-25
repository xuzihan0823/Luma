import ClipForgeCore
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import ClipForgeApp

struct RecordingMicrophoneTests {
    @Test @MainActor func microphoneSelectionSurvivesRelaunchAndOlderOptionsUseDefault() throws {
        let suite = "Luma.RecordingMicrophone.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"fps":60,"quality":"高清","sound":"麦克风","cursor":false,"countdown":5}"#.utf8),
                     forKey: "ClipForge.recordingOptions")
        let settings = RecordingSettings(defaults: defaults)
        #expect(settings.options == RecordingOptions(fps: 60, quality: .high, sound: .mic,
                                                     cursor: false, countdown: 5))
        settings.options.microphoneID = "test-usb"
        settings.options.sound = .silent
        let restored = RecordingSettings(defaults: defaults)
        #expect(restored.options.microphoneID == "test-usb")
        restored.options.sound = .mixed
        restored.options.microphoneID = nil
        #expect(RecordingSettings(defaults: defaults).options.microphoneID == nil)
    }

    @Test func disconnectedMicrophoneNeverFallsBackToOtherDevices() throws {
        #expect(try RecordingMicrophone.validate(nil) { _ in "built-in" } == "built-in")
        #expect(try RecordingMicrophone.validate("usb") { $0 } == "usb")
        #expect(throws: CaptureError.self) {
            try RecordingMicrophone.validate("usb") { _ in nil }
        }
        #expect(throws: CaptureError.self) {
            try RecordingMicrophone.validate("usb") { _ in "built-in" }
        }
        #expect(throws: CaptureError.self) {
            try RecordingMicrophone.validate(nil) { _ in nil }
        }
    }

    @Test func silentAndSystemModesSkipInputLookupAndResumeWaitsForSelectedInput() throws {
        for sound in [RecordingSound.silent, .system] {
            let options = RecordingOptions(sound: sound, microphoneID: "usb")
            let input = try options.microphoneInput(required: true) { _ in
                Issue.record("Unexpected microphone lookup")
                return nil
            }
            #expect(input == nil)
        }
        let options = RecordingOptions(sound: .mic, microphoneID: "usb")
        #expect(throws: CaptureError.self) { try options.microphoneInput(required: true) { _ in nil } }
        #expect(try options.microphoneInput(required: false) { _ in "built-in" } == nil)
        #expect(try options.microphoneInput(required: false) { _ in nil } == nil)
        #expect(try options.microphoneInput(required: false) { $0 } == "usb")
    }

    @Test func screenCaptureKitMicrophoneFollowsRecordingOptionsAndAvailability() {
        guard #available(macOS 15, *) else { return }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        var options = RecordingOptions(sound: .mixed, microphoneID: "usb")
        for available in [true, false, true] {
            options.configureMicrophone(on: config, available: available)
            #expect(config.captureMicrophone == available)
            #expect(config.microphoneCaptureDeviceID == "usb")
            #expect(config.capturesAudio)
        }
        options.sound = .system
        options.configureMicrophone(on: config, available: true)
        #expect(!config.captureMicrophone)
        #expect(config.microphoneCaptureDeviceID == nil)
        options.sound = .mic
        options.microphoneID = nil
        options.configureMicrophone(on: config, available: true)
        #expect(config.captureMicrophone)
        #expect(config.microphoneCaptureDeviceID == nil)
    }

    @Test @MainActor func inputMeterFitsRecordingControls() {
        let width = RecordingControls.size(forMicrophone: true).width -
            RecordingControls.size(forMicrophone: false).width
        for level in [Float.zero, 0.5, 1, .nan] {
            let meter = NSHostingView(rootView: RecordingMicrophoneMeter(level: level))
            #expect(meter.fittingSize.width <= width)
            #expect(meter.fittingSize.height < RecordingControls.size(forMicrophone: true).height)
        }
    }
}
