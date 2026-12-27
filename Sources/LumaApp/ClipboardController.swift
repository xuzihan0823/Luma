import AppKit
import LumaCore
import SwiftUI

@MainActor
final class ClipboardController: NSObject, ObservableObject, NSWindowDelegate {
    let settings: ClipboardSettings
    private let board: NSPasteboard
    private let worker: ClipboardWorker
    let store: AssetStore?
    private var search: HistorySearch
    private let makeSearch: () -> HistorySearch
    private var textEnabled: Bool
    private var smartEnabled: Bool
    private var imageSearchEnabled: Bool { textEnabled || smartEnabled }
    private(set) var indexTransition: Task<Void, Never>?
    private(set) var searchTask: Task<Void, Never>?
    var foregroundBusy: HistorySearch.Busy = { false }
    private(set) var screenshotSync: Task<Void, Never>?
    var copyScreenshot: HistoryAction?
    var reuseScreenshot: HistoryReuseHandler?
    var protectedSources: () -> Set<UUID> = { [] }
    private let source: () -> String?
    private var monitor: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var lastChange: Int
    private var revision = 0
    private var target: NSRunningApplication?
    private var window: SearchPaletteWindow?
    private(set) var importTask: Task<Void, Never>?
    var onImage: ((Data, HistoryReuseAction) async throws -> Void)?
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var filter: HistoryFilter?
    @Published private(set) var importing = false
    @Published private(set) var message: String? {
        didSet { if message != oldValue { resizeWindowForContent() } }
    }
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            updateSearch()
            // A no-match search and an empty field both have zero rows.
            resizeWindowForContent()
        }
    }
    @Published var selected: HistorySource.ID?
    @Published private(set) var items: [HistoryHit] = [] {
        didSet { if items.count != oldValue.count { resizeWindowForContent() } }
    }
    @Published private(set) var searching = false
    @Published private(set) var remaining = 0
    @Published private(set) var incomplete = false

    var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var searchesScreenshots: Bool { filter == .images || (filter == nil && imageSearchEnabled) }

    func toggleFilter(_ value: HistoryFilter) {
        guard settings.history else { return }
        filter = filter == value ? nil : value
        if hasQuery { updateSearch() }
    }

    private var paletteHeight: CGFloat {
        guard hasQuery else { return SearchPaletteLayout.barHeight }
        return SearchPaletteLayout.windowHeight(itemCount: items.count, hasMessage: message != nil)
    }

    init(settings: ClipboardSettings, board: NSPasteboard = .general, worker: ClipboardWorker = ClipboardWorker(),
         store: AssetStore? = nil, search: @escaping @autoclosure () -> HistorySearch = HistorySearch(),
         source: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }) {
        self.settings = settings
        self.board = board
        self.worker = worker
        self.source = source
        self.store = store
        makeSearch = search
        self.search = search()
        textEnabled = settings.imageSearch
        smartEnabled = settings.smartSearch
        lastChange = settings.history ? board.changeCount : 0
        super.init()
    }

    var monitoring: Bool { monitor != nil }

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

    func applyImageSearchSetting() {
        guard textEnabled != settings.imageSearch || smartEnabled != settings.smartSearch else { return }
        textEnabled = settings.imageSearch
        smartEnabled = settings.smartSearch
        screenshotSync?.cancel()
        let old = search
        search = makeSearch()
        if !settings.history { window?.close() }
        window?.title = settings.searchTitle
        updateSearch()
        let previous = indexTransition
        indexTransition = Task { [weak self, search] in
            await previous?.value
            await old.stop()
            guard let self, self.search === search, self.imageSearchEnabled else { return }
            self.screenshotsChanged()
            if self.settings.history && self.revision > 0 {
                await search.synchronize(clips: self.entries, enabled: self.textEnabled, smart: self.smartEnabled,
                                         busy: self.foregroundBusy, notify: self.indexChanged)
            }
        }
    }

    func stop() {
        textEnabled = false
        smartEnabled = false
        screenshotSync?.cancel()
        Task { [search] in await search.stop() }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        reading?.cancel()
        monitor?.cancel()
        monitor = nil
        window?.close()
        entries = []
        query = ""
        items = []
    }

    private func excluded(_ identifier: String) -> Bool {
        settings.excluded.contains(identifier) || [
            "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop"
        ].contains(identifier)
    }

    // Cover copies followed by a switch to a different app between polls.
    @objc private func didLeaveApp(_ event: Notification) {
        guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, excluded(id) else { return }
        reading?.cancel()
        lastChange = board.changeCount
    }

    func poll() async {
        guard settings.history, revision > 0 else { return }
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
            let previous = entries
            entries = result.entries
            message = nil
            if hasQuery && previous != entries { updateSearch() }
            func imageIDs(_ items: [ClipboardEntry]) -> Set<UUID> {
                Set(items.compactMap { if case .png = $0.content { $0.id } else { nil } })
            }
            let opening = if case .open = action { true } else { false }
            if opening || imageIDs(previous) != imageIDs(entries) {
                await search.synchronize(clips: entries, enabled: textEnabled, smart: smartEnabled,
                                         busy: foregroundBusy, notify: indexChanged)
            }
        } catch is CancellationError {
        } catch ClipboardHistory.Failure.full {
            message = L10n.text("收藏已占满容量，请取消部分收藏。")
        } catch {
            message = L10n.text("无法读写本机历史，请检查钥匙串和磁盘权限。")
        }
    }

    func screenshotsChanged() {
        guard let store else { return }
        if searchesScreenshots && hasQuery { updateSearch() }
        screenshotSync?.cancel()
        screenshotSync = Task(priority: .utility) { [search, protectedSources, foregroundBusy, indexChanged, textEnabled, smartEnabled] in
            let assets = await store.allAssets()
            let hidden = protectedSources()
            await search.synchronize(screenshots: assets.filter { !hidden.contains($0.id) },
                                     enabled: textEnabled, smart: smartEnabled, busy: foregroundBusy, notify: indexChanged)
        }
    }

    private var indexChanged: HistorySearch.Notify {
        { [weak self, weak search] in
            guard let self, self.search === search, self.imageSearchEnabled, self.hasQuery,
                  self.filter?.canMatchImageText != false else { return }
            self.updateSearch(refresh: true)
        }
    }

    private func updateSearch(refresh: Bool = false) {
        searchTask?.cancel()
        if !refresh {
            selected = nil
            incomplete = false
            remaining = 0
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searching = !term.isEmpty
        guard searching else {
            if !items.isEmpty { items = [] }
            searchTask = nil
            return
        }
        let clips = settings.history ? entries : []
        let includeScreenshots = searchesScreenshots
        if !refresh { items = [] }
        searchTask = Task(priority: .utility) { [weak self, search, store, protectedSources, textEnabled, smartEnabled, filter] in
            defer { if !Task.isCancelled { self?.searching = false } }
            do {
                if !refresh { try await Task.sleep(for: .milliseconds(100)) }
                let assets = includeScreenshots ? await store?.allAssets() ?? [] : []
                try Task.checkCancellation()
                let hidden = protectedSources()
                let batch = try await search.search(term, entries: clips,
                                                    screenshots: assets.filter { !hidden.contains($0.id) },
                                                    imageText: textEnabled, smart: smartEnabled, filter: filter)
                try Task.checkCancellation()
                guard let self else { return }
                if refresh, let selection = self.selected ?? self.items.first?.id,
                   batch.hits.contains(where: { $0.id == selection }) { self.selected = selection }
                self.items = batch.hits
                self.remaining = batch.remaining
                self.incomplete = batch.incomplete
            } catch {
                if !Task.isCancelled { self?.incomplete = true }
            }
        }
    }

    func show() {
        guard settings.history || imageSearchEnabled else { return }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        target = NSWorkspace.shared.frontmostApplication
        query = ""
        selected = nil
        let size = CGSize(width: SearchPaletteLayout.width, height: paletteHeight)
        let panel = SearchPaletteWindow(size: size, rootView: ClipboardPanel(model: self, settings: settings))
        panel.delegate = self
        panel.handleKeyEvent = { [weak self] event in self?.handle(event) ?? false }
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main {
            panel.setFrameOrigin(origin(for: size, on: screen.visibleFrame))
        }
        window = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func origin(for size: CGSize, on bounds: CGRect) -> NSPoint {
        let maxX = max(bounds.minX, bounds.maxX - size.width)
        let x = min(max((bounds.midX - size.width / 2).rounded(), bounds.minX), maxX)
        let topInset = min(max(bounds.height * 0.13, 72), 180)
        let y = max(bounds.maxY - topInset - size.height, bounds.minY)
        return NSPoint(x: x, y: y)
    }

    private func resizeWindowForContent() {
        guard let window, window.attachedSheet == nil else { return }
        let height = paletteHeight
        guard abs(window.frame.height - height) > 0.5 else { return }
        var frame = window.frame
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        // Keep the hit area in sync even when clearing and immediately typing again.
        window.setFrame(frame, display: true)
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
        filter = nil
        selected = nil
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !importing,
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags.isEmpty && event.keyCode == 53 { window?.close(); return true }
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

    func choose(_ hit: HistoryHit) {
        switch hit.source {
        case .clipboard(let entry): choose(entry)
        case .screenshot(let asset): performScreenshotAction(asset)
        }
    }

    func performScreenshotAction(_ asset: CaptureAsset, action: HistoryReuseAction? = nil) {
        guard let store, !importing else { return }
        importing = true
        importTask = Task { [weak self] in
            let latest = await store.asset(for: asset.id)
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.importing = false } }
            guard latest == asset, asset.hasRedactedExport != true, !self.protectedSources().contains(asset.id) else {
                self.screenshotsChanged()
                return
            }
            if let action {
                self.window?.close()
                self.reuseScreenshot?(asset, action)
            } else if await self.copyScreenshot?(asset) == true, !Task.isCancelled {
                self.finishCopy()
            }
        }
    }

    private func choose(_ item: ClipboardEntry) {
        guard settings.history, entries.contains(where: { $0.id == item.id }) else { return }
        guard ClipboardFormat.write(item.content, to: board) else {
            message = L10n.text("无法写入系统剪贴板。")
            return
        }
        finishCopy()
    }

    private func finishCopy() {
        lastChange = board.changeCount
        window?.close()
        // Return focus so the user can paste manually.
        if let target, target.processIdentifier != getpid(), !target.isTerminated {
            target.activate(options: [])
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
