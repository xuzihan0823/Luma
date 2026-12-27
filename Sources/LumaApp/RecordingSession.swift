import AppKit
import AVFoundation
import LumaCore
import Combine
@preconcurrency import ScreenCaptureKit

enum RecordingMode: String, CaseIterable {
    case display = "全屏", window = "窗口", region = "区域"

    var title: String {
        switch self {
        case .display: L10n.text("全屏")
        case .window: L10n.text("窗口")
        case .region: L10n.text("区域")
        }
    }
    var icon: String {
        switch self {
        case .display: "display"
        case .window: "macwindow"
        case .region: "viewfinder"
        }
    }
}

extension NSScreen {
    var recordingID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

enum RecordingTarget {
    case display(CGDirectDisplayID, CGSize, CGRect?)
    case window(CGWindowID, pid_t)

    @MainActor static func select(_ mode: RecordingMode, displayID: CGDirectDisplayID) async throws -> Self {
        if mode == .window {
            let content = try await ScreenCaptureProvider.fetchShareableContent()
            let candidates = ScreenCaptureProvider.windowCandidates(content)
            let id = try await WindowSelectionOverlayController.select(candidates: candidates)
            guard let owner = content.windows.first(where: { $0.windowID == id })?.owningApplication else {
                throw CaptureError.unavailable(L10n.text("所选窗口已关闭。"))
            }
            return .window(id, owner.processID)
        }
        guard let screen = NSScreen.screens.first(where: { $0.recordingID == displayID }) else {
            throw CaptureError.unavailable(L10n.text("显示器已断开，请重新选择。"))
        }
        let frame = screen.frame
        let rect = mode == .region ? try await SelectionOverlayController.select(screenFrame: frame) : nil
        return .display(displayID, frame.size, rect)
    }

    // SCStream.sourceRect is expressed in top-left logical points, not Retina pixels.
    static func geometry(size: CGSize, scale: Double, selection: CGRect?) throws -> (CGRect, Int, Int) {
        let bounds = CGRect(origin: .zero, size: size)
        let region = selection ?? bounds
        guard bounds.contains(region), !region.isEmpty, scale >= 1, scale.isFinite else {
            throw CaptureError.unavailable(L10n.text("录制区域超出屏幕范围。"))
        }
        let pixels = PixelCoordinateMapper(pointSize: size, scale: scale).pixelRect(for: region)
        guard pixels.width >= 2, pixels.height >= 2, pixels.width <= 8192, pixels.height <= 8192,
              pixels.width * pixels.height <= 33_554_432 else {
            throw CaptureError.unavailable(L10n.text("画面太小或太大，请调整录制范围。"))
        }
        let width = Int(pixels.width) & ~1
        let height = Int(pixels.height) & ~1
        let source = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                            width: Double(width) / scale, height: Double(height) / scale)
        return (source, width, height)
    }

    @MainActor func prepare(_ options: RecordingOptions) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await ScreenCaptureProvider.fetchShareableContent()
        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        let selection: CGRect?
        switch self {
        case let .window(id, owner):
            guard let window = content.windows.first(where: {
                $0.windowID == id && $0.isOnScreen && $0.owningApplication?.processID == owner
            }), owner != ProcessInfo.processInfo.processIdentifier else {
                throw CaptureError.unavailable(L10n.text("所选窗口已关闭或不可见。"))
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            if #available(macOS 14.2, *) { config.includeChildWindows = false }
            selection = nil
        case let .display(id, size, region):
            guard let display = content.displays.first(where: { $0.displayID == id }),
                  NSScreen.screens.contains(where: { $0.recordingID == id && $0.frame.size == size }) else {
                throw CaptureError.unavailable(L10n.text("显示器已断开或分辨率已改变。"))
            }
            // A snapshot of existing windows can't exclude a HUD created later.
            let pid = ProcessInfo.processInfo.processIdentifier
            if content.applications.contains(where: { $0.processID == pid }) {
                filter = ScreenCaptureProvider.makeDisplayFilter(display: display, content: content)
            } else if #available(macOS 14.4, *),
                      let app = try await SCShareableContent.currentProcess.applications.first(where: { $0.processID == pid }) {
                filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
            } else {
                throw CaptureError.unavailable(L10n.text("无法排除 Luma 的控制窗口，请重新开始录制。"))
            }
            selection = region
        }
        let (rect, width, height) = try Self.geometry(size: filter.contentRect.size,
            scale: max(1, Double(filter.pointPixelScale)), selection: selection)
        if selection != nil { config.sourceRect = rect }
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 4
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(options.fps))
        config.showsCursor = options.cursor
        config.capturesAudio = options.sound.systemEnabled
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        return (filter, config)
    }
}

/// macOS 14 has no SCStream microphone output. Keep blocking device work off the UI thread.
private actor LegacyMicrophone {
    private var session: AVCaptureSession?
    func start(id: String, writer: RecordingWriter) throws {
        guard let device = RecordingMicrophone.device(id) else {
            throw CaptureError.unavailable(L10n.text("找不到麦克风。"))
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { throw CaptureError.unavailable(L10n.text("无法使用麦克风。")) }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureError.unavailable(L10n.text("无法读取麦克风。")) }
        output.setSampleBufferDelegate(writer, queue: writer.queue)
        session.addOutput(output)
        session.startRunning()
        self.session = session
    }
    func stop() {
        session?.stopRunning()
        session = nil
    }
}

@MainActor
final class RecordingSession: NSObject, SCStreamDelegate {
    let file: RecordingFile
    private let recordingLock: FileHandle?
    let writer: RecordingWriter
    let target: RecordingTarget
    private let options: RecordingOptions
    private let size: CGSize
    private let microphone = LegacyMicrophone()
    private var stream: SCStream?
    private var microphoneMonitor: Task<Void, Never>?
    private let onFailure: @MainActor @Sendable (String) -> Void

    init(target: RecordingTarget, options: RecordingOptions, config: SCStreamConfiguration,
         folder: URL, onFailure: @escaping @MainActor @Sendable (String) -> Void) async throws {
        self.target = target
        self.options = options
        self.onFailure = onFailure
        let width = config.width, height = config.height
        size = CGSize(width: width, height: height)
        (file, writer, recordingLock) = try await Task.detached(priority: .userInitiated) {
            let file = try RecordingFile(directory: folder)
            let writer = try RecordingWriter(url: file.temporary, width: width, height: height,
                options: options) { message in Task { @MainActor in onFailure(message) } }
            return (file, writer, file.holdForRecording())
        }.value
        super.init()
    }

    func start(_ prepared: (SCContentFilter, SCStreamConfiguration)? = nil) async throws {
        let pair: (SCContentFilter, SCStreamConfiguration)
        if let prepared { pair = prepared } else { pair = try await target.prepare(options) }
        let (filter, config) = pair
        guard size == CGSize(width: config.width, height: config.height) else {
            throw CaptureError.unavailable(L10n.text("画面尺寸变化，已结束本次录制。"))
        }
        // Recheck device availability after selection and countdown.
        let activeInput = try options.microphoneInput(required: prepared != nil)
        if #available(macOS 15, *) {
            options.configureMicrophone(on: config, available: activeInput != nil)
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        if options.sound.systemEnabled {
            try stream.addStreamOutput(writer, type: .audio, sampleHandlerQueue: writer.queue)
        }
        if options.sound.micEnabled {
            if #available(macOS 15, *) {
                try stream.addStreamOutput(writer, type: .microphone, sampleHandlerQueue: writer.queue)
            } else if let activeInput {
                try await microphone.start(id: activeInput, writer: writer)
            }
        }
        self.stream = stream
        writer.begin()
        try await stream.startCapture()
        if options.sound.micEnabled {
            monitorMicrophone(stream: stream, config: config, initial: activeInput)
        }
    }

    // Reconfigure the microphone only, keeping video and system audio running.
    // Buffer a notification during a slow update, then re-check actual device state.
    private func monitorMicrophone(stream: SCStream, config: SCStreamConfiguration, initial: String?) {
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = RecordingMicrophone.changes.sink { continuation.yield(()) }
        continuation.yield(()) // Cover hot-plug events during startCapture().
        microphoneMonitor = Task { [weak self] in
            defer { observer.cancel() }
            var active = initial
            for await _ in events {
                guard !Task.isCancelled, let self, self.stream === stream else { break }
                let input = try? RecordingMicrophone.validate(options.microphoneID)
                guard input != active else { continue }
                do {
                    if #available(macOS 15, *) {
                        options.configureMicrophone(on: config, available: input != nil)
                        try await stream.updateConfiguration(config)
                    } else {
                        await microphone.stop()
                        if let input, !Task.isCancelled {
                            try await microphone.start(id: input, writer: writer)
                        }
                    }
                    active = input
                } catch {
                    // The writer reports missing samples. Retry on the next device change.
                    active = nil
                }
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let id = ObjectIdentifier(stream)
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self, let current = self.stream, ObjectIdentifier(current) == id else { return }
            self.onFailure(message)
        }
    }

    @discardableResult func pause() async throws -> Double {
        let current = stream
        stream = nil
        let end = RecordingWriter.now
        microphoneMonitor?.cancel()
        // Always stop both sources, even if flushing the final samples fails.
        async let duration = writer.pause(at: end)
        await microphoneMonitor?.value
        microphoneMonitor = nil
        await microphone.stop()
        try await current?.stopCapture()
        return try await duration
    }
}
