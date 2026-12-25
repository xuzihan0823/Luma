import AVFoundation
import ClipForgeCore
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import ClipForgeApp

struct ScreenRecordingTests {
    @Test func regionInPointsAndEvenPixelDimensions() throws {
        let size = CGSize(width: 1600, height: 900)
        let (rect, width, height) = try RecordingTarget.geometry(size: size, scale: 2,
            selection: CGRect(x: 40, y: 100, width: 301.5, height: 200))
        #expect(rect == CGRect(x: 40, y: 600, width: 301, height: 200))
        #expect(width == 602 && height == 400)
        #expect(throws: CaptureError.self) {
            try RecordingTarget.geometry(size: size, scale: 1, selection: CGRect(x: -1, y: 0, width: 32, height: 32))
        }
    }

    @Test func migrateShortcuts() throws {
        let json = #"{"region":{"keyCode":22,"modifiers":4352},"display":"commandControl3","window":"commandControl4","longCapture":"commandControl5"}"#
        var settings = try JSONDecoder().decode(HotKeyPreferences.self, from: Data(json.utf8))
        #expect(settings.region == .commandControl6)
        #expect(settings.screenRecording == .commandControl2)
        #expect(!settings.hasDuplicates)
        settings.screenRecording = .commandOption3
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(HotKeyPreferences.self, from: saved) == settings)
        settings.region = settings.screenRecording
        #expect(settings.hasDuplicates)
    }

    @Test @MainActor func recordingSettingsPersistAcrossLaunches() throws {
        let suite = "Luma.RecordingSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = RecordingSettings(defaults: defaults)
        #expect(settings.options == RecordingOptions())
        #expect(settings.folder == RecordingSettings.defaultFolder)
        #expect(settings.isDefaultFolder)

        let model = RecordingCoordinator(settings: settings, permission: {}, report: { _ in }, activity: { _ in })
        model.options.fps = 60
        model.options.quality = .high
        model.options.sound = .mixed
        model.options.cursor = false
        model.options.countdown = 10
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("luma-recording-\(UUID())")
        settings.folder = folder

        let reloaded = RecordingSettings(defaults: defaults)
        #expect(reloaded.options == model.options)
        #expect(reloaded.folder.path == folder.path)
        #expect(!reloaded.isDefaultFolder)

        let viewModel = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(),
                                          recordingSettings: reloaded,
                                          translationDefaults: defaults)
        #expect(viewModel.recordingSettings === reloaded)
        viewModel.resetRecordingFolder()
        #expect(reloaded.folder == RecordingSettings.defaultFolder)
        #expect(RecordingSettings(defaults: defaults).folder == RecordingSettings.defaultFolder)

        defaults.set(Data(#"{"fps":24,"quality":"balanced","sound":"silent","cursor":true,"countdown":7}"#.utf8),
                     forKey: "ClipForge.recordingOptions")
        let sanitized = RecordingSettings(defaults: defaults)
        #expect(sanitized.options.fps == 30)
        #expect(sanitized.options.countdown == 3)
        #expect(sanitized.options.quality == .balanced)
    }

    private func silence(rate: Int, channels: Int, host: Double) throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                                                channels: AVAudioChannelCount(channels), interleaved: false))
        let frames = rate / 100
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        for c in 0..<channels { buffer.floatChannelData?[c].initialize(repeating: 0, count: frames) }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
            presentationTimeStamp: CMTime(seconds: host, preferredTimescale: 48000), decodeTimeStamp: .invalid)
        #expect(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        let result = try #require(sample)
        #expect(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr)
        return result
    }

    @Test func realMP4WithMixedAudioAndPause() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try RecordingFile(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try RecordingWriter(url: file.temporary, width: 320, height: 200,
                                         options: RecordingOptions(sound: .mixed)) { Issue.record("\($0)") }
        for host in [100.0, 110.0] {
            writer.begin()
            try writer.queue.sync {
                var image: CVPixelBuffer?
                #expect(CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess)
                let frame = try #require(image)
                CVPixelBufferLockBaseAddress(frame, [])
                memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
                CVPixelBufferUnlockBaseAddress(frame, [])
                try writer.appendVideo(frame, host: host)
                for i in 0..<30 {
                    let t = host + Double(i) / 100
                    try writer.appendAudio(silence(rate: 48000, channels: 2, host: t), host: t, microphone: false)
                    try writer.appendAudio(silence(rate: 44100, channels: 1, host: t), host: t, microphone: true)
                }
            }
            _ = try await writer.pause(at: host + 0.3)
        }
        try await writer.finish()
        try file.publish()
        let asset = AVURLAsset(url: file.destination)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(video.count == 1 && audio.count == 1)
        #expect(try await video.first?.load(.naturalSize) == CGSize(width: 320, height: 200))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 0.6) < 0.07)
        let audioDuration = try await audio.first?.load(.timeRange).duration.seconds ?? 0
        #expect(abs(audioDuration - duration) < 0.08)
        #expect(try await asset.load(.isPlayable))
    }
}

extension ScreenRecordingTests {
    // Opt in only on a Mac with capture access. Never record the user's desktop or audio.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUMA_TEST_RECORDING"] == "1"))
    @MainActor func recordOnlyTestWindow() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess())
        let suite = "Luma.RecordingTest.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = RecordingCoordinator(settings: RecordingSettings(defaults: defaults),
            permission: {}, report: { _ in }, activity: { _ in })
        let panel = GlassPanelWindow(title: "录制测试", initialSize: RecordingSetup.size,
                                     rootView: RecordingSetup(model: model))
        model.options.sound = .mixed
        panel.orderFrontRegardless()
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(400))
        let content = try await ScreenCaptureProvider.fetchShareableContent()
        let window = try #require(content.windows.first { $0.windowID == panel.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = try ScreenCaptureProvider.windowConfiguration(size: filter.contentRect.size,
                                                                   scale: CGFloat(filter.pointPixelScale))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = RecordingTarget.window(window.windowID, ProcessInfo.processInfo.processIdentifier)
        let session = try await RecordingSession(target: target, options: .init(), config: config, folder: dir) {
            Issue.record("\($0)")
        }
        for mode in [RecordingMode.region, .window] {
            try await session.start((filter, config))
            try await Task.sleep(for: .milliseconds(420))
            model.mode = mode
            try await Task.sleep(for: .milliseconds(340))
            let elapsed = try await session.pause()
            #expect(elapsed > 0)
            try await Task.sleep(for: .milliseconds(400))
        }
        try await session.writer.finish()
        try session.file.publish()
        let asset = AVURLAsset(url: session.file.destination)
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 1 && duration < 2.2)
        #expect(try await asset.load(.isPlayable))
        let screen = try #require(panel.screen)
        let area = CGRect(x: 8, y: 16, width: 320, height: 240)
        let display = RecordingTarget.display(screen.recordingID, screen.frame.size, area)
        let (_, config2) = try await display.prepare(RecordingOptions(fps: 60))
        #expect(config2.sourceRect.minY == screen.frame.height - area.maxY)
        #expect(config2.minimumFrameInterval == CMTime(value: 1, timescale: 60))
        if let path = ProcessInfo.processInfo.environment["LUMA_RECORDING_PREVIEW"] {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let (image, _) = try await generator.image(at: .zero)
            let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path))
        }
    }
}

extension ScreenRecordingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUMA_TEST_RECORDING"] == "1"))
    @MainActor func verifyDisplayAndCropWithIsolatedSurface() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess())
        let screen = try #require(NSScreen.main)
        let area = CGRect(x: 50, y: 75, width: 240, height: 180)
        let frame = area.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.backgroundColor = .blue
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.orderFrontRegardless()
        panel.display()
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(240))
        let content = try await ScreenCaptureProvider.fetchShareableContent()
        let display = try #require(content.displays.first { $0.displayID == screen.recordingID })
        let window = try #require(content.windows.first { $0.windowID == panel.windowNumber })
        let onlyTestWindow = SCContentFilter(display: display, including: [window])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let options = RecordingOptions(fps: 60, cursor: false)
        for selection in [area, nil] {
            let target = RecordingTarget.display(screen.recordingID, screen.frame.size, selection)
            let (_, config) = try await target.prepare(options)
            let session = try await RecordingSession(target: target, options: options, config: config, folder: dir) {
                Issue.record("\($0)")
            }
            try await session.start((onlyTestWindow, config))
            try await Task.sleep(for: .milliseconds(750))
            let elapsed = try await session.pause()
            #expect(elapsed > 0)
            try await session.writer.finish()
            try session.file.publish()
            let asset = AVURLAsset(url: session.file.destination)
            let (image, _) = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
            #expect(image.width == config.width && image.height == config.height)
            if selection != nil {
                let bitmap = NSBitmapImageRep(cgImage: image)
                let center = try #require(bitmap.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
                #expect(center.blueComponent > 0.8 && center.redComponent < 0.2)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LUMA_TEST_RECORDING"] == "1"))
    @MainActor func countdownCancellation() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess())
        var active = [Bool]()
        let suite = "Luma.RecordingTest.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = RecordingCoordinator(settings: RecordingSettings(defaults: defaults),
            permission: { Issue.record("permission") },
            report: { Issue.record("\($0)") }, activity: { active.append($0) })
        model.mode = .display
        model.options.countdown = 10
        model.begin()
        model.begin()
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.phase == .countdown)
        model.hideHUD()
        model.show()
        model.stop()
        try await Task.sleep(for: .milliseconds(150))
        #expect(!model.busy)
        #expect(active == [true, false])
    }
}
