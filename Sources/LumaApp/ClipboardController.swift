import AppKit
import LumaCore
import SwiftUI

@MainActor
final class ClipboardController: NSObject, ObservableObject, NSWindowDelegate {
    let settings: ClipboardSettings
    private let board: NSPasteboard
    private let worker: ClipboardWorker
    private let source: () -> String?
    private var monitor: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var lastChange: Int
    private var revision = 0
    private var target: NSRunningApplication?
    private var pasteTask: Task<Void, Never>?
    private var window: GlassPanelWindow?
    private var importTask: Task<Void, Never>?
    var onImage: ((Data, HistoryReuseAction) async throws -> Void)?
    var onRecover: (() -> Void)?
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var paused = false
    @Published private(set) var importing = false
    @Published private(set) var message: String?
    @Published var query = ""
    @Published var selected: UUID?

    init(settings: ClipboardSettings, board: NSPasteboard = .general, worker: ClipboardWorker = ClipboardWorker(),
         source: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }) {
        self.settings = settings
        self.board = board
        self.worker = worker
        self.source = source
        lastChange = board.changeCount
        super.init()
    }

    func start() {
        guard monitor == nil, settings.history else { return }
        lastChange = board.changeCount
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didLeaveApp(_:)),
            name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        monitor = Task { [weak self] in
            await self?.apply(.open)
            var nextTrim = Date.now.addingTimeInterval(600)
            while !Task.isCancelled, self != nil {
                do { try await Task.sleep(for: .milliseconds(400), tolerance: .milliseconds(80)) }
                catch { return }
                if Date.now >= nextTrim {
                    await self?.apply(.trim)
                    nextTrim = Date.now.addingTimeInterval(600)
                }
                await self?.poll()
            }
        }
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        reading?.cancel()
        monitor?.cancel()
        monitor = nil
        pasteTask?.cancel()
        window?.close()
        entries = []
        query = ""
    }

    func togglePause() {
        reading?.cancel()
        paused.toggle()
        lastChange = board.changeCount
    }

    private func excluded(_ identifier: String) -> Bool {
        settings.excluded.contains(identifier) || [
            "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop"
        ].contains(identifier)
    }

    // Cover copies followed by a switch to a different app between polls.
    @objc private func didLeaveApp(_ event: Notification) {
        guard !paused, let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, excluded(id) else { return }
        reading?.cancel()
        lastChange = board.changeCount
    }

    func poll() async {
        guard settings.history, !paused, revision > 0 else { return }
        let change = board.changeCount
        guard change != lastChange else { return }
        lastChange = change
        if let app = source(), excluded(app) { return }
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny {
            message = L10n.text("系统已禁止读取剪贴板，请在系统设置中允许 Luma 访问。")
            return
        }
        let task = Task { await self.apply(.read(self.board.name.rawValue, change)) }
        reading = task
        await task.value
        reading = nil
    }

    func apply(_ action: ClipboardWorker.Action) async {
        guard settings.history, !Task.isCancelled else { return }
        do {
            guard let result = try await worker.perform(action, days: settings.days, limit: settings.limit),
                  settings.history, !Task.isCancelled, result.revision > revision else { return }
            revision = result.revision
            entries = result.entries
            message = nil
            if !entries.contains(where: { $0.id == selected }) { selected = nil }
        } catch is CancellationError {
        } catch ClipboardHistory.Failure.full {
            message = L10n.text("收藏已占满容量，请取消部分收藏。")
        } catch {
            message = L10n.text("无法读写本机历史，请检查钥匙串和磁盘权限。")
        }
    }

    var filtered: [ClipboardEntry] {
        query.isEmpty ? entries : entries.filter { $0.label.localizedCaseInsensitiveContains(query) }
    }

    func show() {
        guard settings.history else { return }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        pasteTask?.cancel()
        target = NSWorkspace.shared.frontmostApplication
        query = ""
        selected = nil
        let panel = GlassPanelWindow(title: L10n.text("剪贴板历史"), initialSize: .init(width: 530, height: 450),
                                     resizable: true, rootView: ClipboardPanel(model: self, settings: settings))
        panel.contentMinSize = NSSize(width: 470, height: 330)
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.handleKeyEvent = { [weak self] event in self?.handle(event) ?? false }
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            let bounds = screen.visibleFrame
            let x = min(max(point.x - panel.frame.width / 2, bounds.minX), bounds.maxX - panel.frame.width)
            let y = min(max(point.y - panel.frame.height + 52, bounds.minY), bounds.maxY - panel.frame.height)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        window = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard window?.attachedSheet == nil, !importing, NSApp.modalWindow == nil else { return }
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        importTask?.cancel()
        importing = false
        window = nil
        query = ""
        selected = nil
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !importing,
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags.isEmpty && event.keyCode == 53 { window?.close(); return true }
        let items = filtered
        guard !items.isEmpty else { return false }
        let index = items.firstIndex { $0.id == selected } ?? 0
        if flags == .command, let digit = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(digit),
           items.count >= digit {
            choose(items[digit - 1])
            return true
        }
        guard flags.isEmpty else { return false }
        switch event.keyCode {
        case 125: selected = items[min(items.count - 1, index + 1)].id
        case 126: selected = items[max(0, index - 1)].id
        case 36, 76: choose(items[index])
        default: return false
        }
        return true
    }

    func choose(_ item: ClipboardEntry) {
        guard settings.history, entries.contains(where: { $0.id == item.id }) else { return }
        guard ClipboardFormat.write(item.content, to: board) else {
            message = L10n.text("无法写入系统剪贴板。")
            return
        }
        lastChange = board.changeCount
        window?.close()
        guard let target, target.processIdentifier != getpid(), !target.isTerminated,
              target.activate(options: []), settings.autoPaste, AXIsProcessTrusted() else { return }
        // Never send a paste to another app or send newer clipboard contents.
        pasteTask = Task { [weak self, lastChange] in
            for _ in 0..<15 {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                guard let self, self.settings.history, self.settings.autoPaste,
                      self.board.changeCount == lastChange, !target.isTerminated else { return }
                guard target.isActive else { continue }
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { return }
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(target.processIdentifier)
                up.postToPid(target.processIdentifier)
                return
            }
        }
    }

    func reuse(_ entry: ClipboardEntry, action: HistoryReuseAction) {
        guard case .png(let data) = entry.content, let onImage, !importing else { return }
        importing = true
        importTask = Task { [weak self] in
            do {
                try await onImage(data, action)
                if !Task.isCancelled { self?.window?.close() }
            } catch {
                guard !Task.isCancelled else { return }
                self?.importing = false
                self?.message = L10n.text("无法将图片加入截图历史。")
            }
        }
    }
}

extension ClipboardEntry {
    var label: String {
        switch content {
        case .png: L10n.text("图片")
        case .files(let files): files.map(\.lastPathComponent).joined(separator: " · ")
        case .text(let text), .link(let text): text
        }
    }
    var symbol: String {
        switch content {
        case .png: "photo"
        case .files: "doc"
        case .text: "text.alignleft"
        case .link: "link"
        }
    }
}
