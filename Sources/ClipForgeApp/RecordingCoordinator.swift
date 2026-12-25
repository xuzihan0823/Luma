import AppKit
import AVFoundation
import ClipForgeCore
import SwiftUI

@MainActor
final class RecordingCoordinator: ObservableObject {
    enum Phase { case idle, selecting, countdown, starting, recording, pausing, paused, saving }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var seconds = 0
    @Published private(set) var activeMicEnabled = false
    @Published private(set) var microphoneLevel: Float = 0
    @Published private(set) var audioWarning: String?
    @Published var mode = RecordingMode.region
    @Published var displayID = CGMainDisplayID()

    private let settings: RecordingSettings
    private let onOpenSettings: () -> Void

    var options: RecordingOptions {
        get { settings.options }
        set { settings.options = newValue }
    }

    var folder: URL { settings.folder }
    var busy: Bool { phase != .idle }
    var canToggle: Bool { phase == .recording || phase == .paused }
    var canStop: Bool { canToggle || phase == .countdown || phase == .starting || phase == .pausing }
    private var setup: GlassPanelWindow?
    private var hud: NSPanel?
    private var session: RecordingSession?
    private var timer: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var generation = UUID()
    private var stopRequested = false
    private var quitting = false
    private var issue: String?
    private let permission: () -> Void
    private let report: (String) -> Void
    private let activity: (Bool) -> Void

    init(settings: RecordingSettings = RecordingSettings(),
         permission: @escaping () -> Void, report: @escaping (String) -> Void,
         activity: @escaping (Bool) -> Void, onOpenSettings: @escaping () -> Void = {}) {
        self.settings = settings
        self.permission = permission
        self.report = report
        self.activity = activity
        self.onOpenSettings = onOpenSettings
    }

    func show() {
        if busy {
            if phase != .selecting { hud?.orderFrontRegardless() }
            return
        }
        if setup?.isVisible != true {
            displayID = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.recordingID
                ?? CGMainDisplayID()
            setup = GlassPanelWindow(title: "屏幕录制", initialSize: RecordingSetup.size,
                                     rootView: RecordingSetup(model: self))
            setup?.level = .floating
        }
        NSApp.activate(ignoringOtherApps: true)
        setup?.makeKeyAndOrderFront(nil)
    }

    func dismissSetup() {
        setup?.close()
        setup = nil
    }

    func openSettings() {
        dismissSetup()
        onOpenSettings()
    }

    private func showHUD() {
        let size = RecordingControls.size(forMicrophone: activeMicEnabled)
        let rect = CGRect(origin: .zero, size: size)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        let view = NSHostingView(rootView: RecordingControls(model: self))
        view.sizingOptions = []
        view.frame = rect
        view.autoresizingMask = [.width, .height]
        panel.installGlassContent(view)
        if #available(macOS 26, *) { (panel.contentView as? NSGlassEffectView)?.cornerRadius = size.height / 2 }
        panel.title = "录制控制条"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let screen = NSScreen.screens.first { $0.recordingID == displayID } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 20))
        }
        hud = panel
        panel.orderFrontRegardless()
    }

    func hideHUD() { hud?.orderOut(nil) }

    func begin() {
        guard !busy else { return }
        dismissSetup()
        guard CGPreflightScreenCaptureAccess() else { permission(); return }
        phase = .selecting
        let token = UUID()
        let options = self.options
        activeMicEnabled = options.sound.micEnabled
        let folder = self.folder
        generation = token
        preparation = Task { [weak self] in
            guard let self else { return }
            do {
                if options.sound.micEnabled {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw CaptureError.unavailable("请在「系统设置 → 隐私与安全性 → 麦克风」允许 Luma 访问麦克风，或选择静音、系统声音。")
                    }
                    try RecordingMicrophone.validate(options.microphoneID)
                }
                let target = try await RecordingTarget.select(mode, displayID: displayID)
                try Task.checkCancellation()
                phase = .countdown
                seconds = options.countdown
                showHUD()
                activity(true)
                while seconds > 0 {
                    try await Task.sleep(for: .seconds(1))
                    seconds -= 1
                }
                try Task.checkCancellation()
                phase = .starting
                let pair = try await target.prepare(options)
                if stopRequested { reset(); return }
                let current = try await RecordingSession(target: target, options: options, config: pair.1,
                                                         folder: folder) { [weak self] message in
                    guard let self, generation == token else { return }
                    self.issue = message
                    self.stop()
                }
                session = current
                try await current.start(pair)
                started(current)
            } catch {
                if session != nil {
                    issue = error.localizedDescription
                    finish()
                } else {
                    reset()
                    if error as? CaptureError == .permissionDenied { permission() }
                    else if !(error is CancellationError) && error as? CaptureError != .cancelled {
                        report(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func started(_ current: RecordingSession) {
        if stopRequested { finish(); return }
        phase = .recording
        let interval = Duration.milliseconds(activeMicEnabled ? 100 : 250)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let status = await current.writer.tick()
                guard !Task.isCancelled, self?.session === current else { return }
                if self?.seconds != Int(status.seconds) { self?.seconds = Int(status.seconds) }
                if self?.microphoneLevel != status.microphoneLevel { self?.microphoneLevel = status.microphoneLevel }
                if self?.audioWarning != status.audioWarning { self?.audioWarning = status.audioWarning }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        microphoneLevel = 0
        audioWarning = nil
    }

    func togglePause() {
        guard canToggle, let current = session else { return }
        let pausing = phase == .recording
        phase = pausing ? .pausing : .starting
        stopTimer()
        Task {
            do {
                if pausing {
                    seconds = Int(try await current.pause())
                    if stopRequested { finish() } else { phase = .paused }
                } else {
                    try await current.start()
                    started(current)
                }
            } catch {
                issue = error.localizedDescription
                finish()
            }
        }
    }

    func displayChanged() {
        guard let session, case let .display(id, size, _) = session.target,
              !NSScreen.screens.contains(where: { $0.recordingID == id && $0.frame.size == size }) else { return }
        issue = "显示器已断开或分辨率已改变。"
        stop()
    }

    func requestQuit() -> NSApplication.TerminateReply {
        guard busy else { return .terminateNow }
        guard phase != .selecting else { return .terminateCancel }
        quitting = true
        stop()
        return .terminateLater
    }

    func stop() {
        switch phase {
        case .countdown: preparation?.cancel()
        case .starting, .pausing: stopRequested = true
        case .recording, .paused: finish()
        default: break
        }
    }

    private func finish() {
        guard phase != .saving, let current = session else { return }
        phase = .saving
        stopTimer()
        Task {
            do { try await current.pause() } catch { issue = issue ?? error.localizedDescription }
            do {
                try await current.writer.finish()
                let file = current.file
                try await Task.detached { try file.publish() }.value
                let error = issue
                let reveal = !quitting
                reset()
                if reveal { NSWorkspace.shared.activateFileViewerSelecting([file.destination]) }
                if let error { report("录制已中断，已保存可用部分。\n\(error)") }
            } catch {
                let url = current.file.temporary
                let recovery = FileManager.default.fileExists(atPath: url.path)
                    ? "\n临时文件保留在 \(url.path)" : ""
                let reason = issue ?? error.localizedDescription
                if quitting {
                    quitting = false
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
                reset()
                report("\(reason)\(recovery)")
            }
        }
    }

    private func reset() {
        generation = UUID()
        session = nil
        preparation = nil
        stopTimer()
        hud?.close()
        hud = nil
        activity(false)
        phase = .idle
        activeMicEnabled = false
        issue = nil
        stopRequested = false
        seconds = 0
        if quitting {
            quitting = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}
