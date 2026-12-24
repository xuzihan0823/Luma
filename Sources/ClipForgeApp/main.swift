import AppKit
import CoreGraphics
import ClipForgeCore

@main
@MainActor
final class ClipForgeAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    static func main() {
        let application = NSApplication.shared
        let delegate = ClipForgeAppDelegate()
        application.delegate = delegate
        application.run()
    }

    private var statusItem: NSStatusItem!
    private var coordinator: CaptureCoordinator!
    private var assetStore: AssetStore!
    private var blurEditor: BlurEditorWindowController?
    private var pendingLongCaptureAction: LongCaptureCompletionAction = .preview
    private let historyMenu = NSMenu(title: "截图历史")
    private var historyTask: Task<Void, Never>?
    private var screenParametersObserver: NSObjectProtocol?
    private static let retentionKey = "ClipForge.historyRetentionDays"
    private static let retentionStartKey = "ClipForge.historyRetentionStart"
    private var retentionDays: Int { UserDefaults.standard.object(forKey: Self.retentionKey) as? Int ?? 7 }
    private lazy var resultActions = ResultActions(
        onOpenTranslationSettings: { [weak self] in
            self?.showSettings(tab: .translation)
        }
    )
    private lazy var pinWindowManager = PinWindowManager(resultActions: resultActions) { [weak self] asset in
        self?.openBlurEditor(for: asset)
    }
    private let hotKeyManager = GlobalHotKeyManager()
    private let shortcutWarning = NSMenuItem(title: "", action: #selector(openHotKeys), keyEquivalent: "")
    private lazy var permissionGuide = PermissionGuideController(
        hotKeyPreferencesProvider: { [weak self] in
            self?.hotKeyManager.preferences ?? .defaults
        }
    )
    private lazy var settingsWindow = SettingsWindowController(
        hotKeyManager: hotKeyManager,
        onTranslationSettingsChanged: { [weak self] in
            self?.resultActions.refreshTranslationSettings()
        }
    )
    private lazy var resultToolbar = CaptureResultToolbarController(
        pinWindowManager: pinWindowManager,
        resultActions: resultActions,
        onBlur: { [weak self] asset in self?.openBlurEditor(for: asset) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let assetRoot = AssetStore.defaultRootURL
        let store = AssetStore(rootURL: assetRoot)
        assetStore = store
        let provider = ScreenCaptureProvider(
            assetDirectory: assetRoot,
            onLongCaptureAction: { [weak self] action in
                self?.pendingLongCaptureAction = action
            }
        )
        coordinator = CaptureCoordinator(provider: provider, assetStore: store)
        hotKeyManager.onCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .region:
                self.captureRegion()
            case .display:
                self.captureDisplay()
            case .window:
                self.captureWindow()
            case .longCapture:
                self.captureLong()
            }
        }
        hotKeyManager.onRegistrationFailure = { command in
            NSLog("ClipForge 热键注册失败: \(command)")
        }
        hotKeyManager.onAvailabilityChanged = { [weak self] in
            guard let self else { return }
            let keys = self.hotKeyManager.unavailable.map { self.hotKeyManager.preferences.option(for: $0).displayName }
            self.shortcutWarning.isHidden = keys.isEmpty
            self.shortcutWarning.title = "快捷键不可用：\(keys.joined(separator: "、"))，点此更改…"
        }
        hotKeyManager.registerDefaults()

        NSApp.setActivationPolicy(.accessory)
        installStandardEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = makeStatusItemImage()
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "Luma"
        statusItem.menu = makeMenu()
        if UserDefaults.standard.object(forKey: Self.retentionStartKey) == nil {
            UserDefaults.standard.set(Date(), forKey: Self.retentionStartKey)
        }
        historyTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshHistory(cleanup: true)
                do { try await Task.sleep(for: .seconds(3600)) } catch { break }
            }
        }

        if !CGPreflightScreenCaptureAccess(),
           !UserDefaults.standard.bool(forKey: PermissionGuideController.didShowUserDefaultsKey) {
            permissionGuide.show()
        }

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await ScreenCaptureProvider.invalidateDisplayFilterCache()
                await ScreenCaptureProvider.warmUpDisplayFilterCache()
            }
        }

        Task {
            await ScreenCaptureProvider.warmUpDisplayFilterCache()
        }

        Task {
            try? await Task.sleep(for: .seconds(1))
            VisionOCRService.warmUp()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        historyTask?.cancel()
        hotKeyManager.stop()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "区域截图", action: #selector(captureRegion), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "全屏截图", action: #selector(captureDisplay), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "窗口截图", action: #selector(captureWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "滚动长截图", action: #selector(captureLong), keyEquivalent: ""))
        menu.addItem(shortcutWarning)
        menu.addItem(NSMenuItem(title: "最近截图做贴纸", action: #selector(pinLatest), keyEquivalent: "p"))
        menu.addItem(NSMenuItem(title: "复制最近截图", action: #selector(copyLatest), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: "保存最近截图", action: #selector(saveLatest), keyEquivalent: "s"))
        menu.addItem(NSMenuItem(title: "提取最近截图文字", action: #selector(ocrLatest), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "模糊最近截图", action: #selector(blurLatest), keyEquivalent: "b"))
        menu.addItem(withTitle: "截图历史", action: nil, keyEquivalent: "").submenu = historyMenu
        menu.addItem(NSMenuItem(title: "屏幕录制权限设置…", action: #selector(showPermissionGuide), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出 Luma", action: #selector(terminate), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
            if item.keyEquivalent.isEmpty == false {
                item.keyEquivalentModifierMask = [.command]
            }
        }
        return menu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(pinLatest), #selector(copyLatest), #selector(saveLatest), #selector(ocrLatest), #selector(blurLatest):
            return coordinator.latestAsset != nil
        default: return true
        }
    }

    private func installStandardEditMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    @objc private func captureRegion() {
        Task { await performCapture(.region) }
    }

    @objc private func captureDisplay() {
        Task { await performCapture(.display) }
    }

    @objc private func captureWindow() {
        Task { await performCapture(.window) }
    }

    @objc private func captureLong() {
        Task { await performCapture(.longCapture) }
    }

    private func performCapture(_ command: CaptureCommand) async {
        guard let asset = await coordinator.start(command) else {
            if command == .longCapture, coordinator.lastError != .busy { pendingLongCaptureAction = .preview }
            switch coordinator.lastError {
            case .permissionDenied: permissionGuide.show()
            case .busy, .cancelled, nil: break
            case let .unavailable(message): resultActions.showError(title: "截图失败", message: message)
            }
            return
        }
        let action = command == .longCapture ? pendingLongCaptureAction : .preview
        pendingLongCaptureAction = .preview
        switch action {
        case .preview: resultToolbar.show(asset: asset)
        case .copy: resultActions.copyImage(asset: asset)
        case .save: resultActions.saveImage(asset: asset)
        case .pin: pinWindowManager.show(asset: asset)
        case .ocr: resultActions.recognizeText(asset: asset)
        }
        await refreshHistory()
    }

    private func refreshHistory(cleanup: Bool = false, clearBefore: Date? = nil) async {
        var removed = Set<UUID>()
        if clearBefore != nil || (cleanup && retentionDays > 0) {
            var active = pinWindowManager.activeAssetIDs
            if let id = blurEditor?.activeAssetID { active.insert(id) }
            if let id = resultToolbar.activeAssetID { active.insert(id) }
            let start = UserDefaults.standard.object(forKey: Self.retentionStartKey) as? Date ?? .now
            let cutoff = clearBefore ?? Date().addingTimeInterval(-Double(retentionDays) * 86400)
            do {
                removed = try await assetStore.prune(since: clearBefore == nil ? start : .distantPast,
                                                     before: cutoff, keeping: active)
            } catch {
                resultActions.showError(title: "清理截图历史失败", message: error.localizedDescription)
            }
        }
        await coordinator.restoreLatest(removing: removed)
        let recent = await assetStore.recentAssets(limit: 10)
        historyMenu.removeAllItems()
        if recent.isEmpty { historyMenu.addItem(withTitle: "暂无截图", action: nil, keyEquivalent: "") }
        for asset in recent {
            let date = asset.createdAt.formatted(date: .abbreviated, time: .standard)
            let row = historyMenu.addItem(withTitle: "\(date)  ·  \(asset.pixelWidth) × \(asset.pixelHeight)",
                                          action: #selector(showHistoryItem(_:)), keyEquivalent: "")
            row.representedObject = asset
        }
        historyMenu.addItem(.separator())
        historyMenu.addItem(withTitle: "在访达中显示截图目录", action: #selector(showHistoryFolder), keyEquivalent: "")
        let retention = NSMenu(title: "新截图保留时间")
        for days in [1, 7, 30, 0] {
            let item = retention.addItem(withTitle: days == 0 ? "永久保留" : "\(days) 天",
                                         action: #selector(setRetention(_:)), keyEquivalent: "")
            item.target = self
            item.tag = days
            item.state = days == retentionDays ? .on : .off
        }
        historyMenu.addItem(withTitle: "新截图保留时间", action: nil, keyEquivalent: "").submenu = retention
        historyMenu.addItem(withTitle: "清理未打开的截图…", action: #selector(clearHistory), keyEquivalent: "")
        for row in historyMenu.items where row.action != nil { row.target = self }
    }

    @objc private func showHistoryItem(_ item: NSMenuItem) {
        if let asset = item.representedObject as? CaptureAsset { resultToolbar.show(asset: asset) }
    }

    @objc private func showHistoryFolder() {
        do {
            try FileManager.default.createDirectory(at: assetStore.rootURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(assetStore.rootURL)
        } catch { resultActions.showError(title: "无法打开截图目录", message: error.localizedDescription) }
    }

    @objc private func setRetention(_ item: NSMenuItem) {
        guard item.tag != retentionDays else { return }
        if item.tag > 0 && (retentionDays == 0 || item.tag < retentionDays) {
            let alert = NSAlert()
            alert.messageText = "将新截图保留时间缩短到 \(item.tag) 天？"
            alert.informativeText = "启用历史管理后创建、已超过期限的截图将被永久清理。正在预览、编辑或贴图的截图会等到关闭后再清理。旧版截图和另存的文件不受影响。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "缩短并清理").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        UserDefaults.standard.set(item.tag, forKey: Self.retentionKey)
        Task { await refreshHistory(cleanup: true) }
    }

    @objc private func clearHistory() {
        let cutoff = Date()
        let alert = NSAlert()
        alert.messageText = "永久清理未打开的截图？"
        alert.informativeText = "包括所有旧版截图和打码前的原图。正在预览、编辑、贴图的截图和另存的文件会保留。此操作无法撤销。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "永久清理").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { Task { await refreshHistory(clearBefore: cutoff) } }
    }

    @objc private func pinLatest() {
        guard let asset = coordinator.latestAsset else { return }
        pinWindowManager.show(asset: asset)
    }

    @objc private func copyLatest() {
        guard let asset = coordinator.latestAsset else { return }
        resultActions.copyImage(asset: asset)
    }

    @objc private func saveLatest() {
        guard let asset = coordinator.latestAsset else { return }
        resultActions.saveImage(asset: asset)
    }

    @objc private func ocrLatest() {
        guard let asset = coordinator.latestAsset else { return }
        resultActions.recognizeText(asset: asset)
    }

    @objc private func blurLatest() {
        guard let asset = coordinator.latestAsset else { return }
        openBlurEditor(for: asset)
    }

    private func openBlurEditor(for asset: CaptureAsset) {
        blurEditor?.close()
        let originalAssetID = asset.id
        let editor = BlurEditorWindowController(
            assetStore: assetStore,
            resultActions: resultActions,
            onPinAsset: { [weak self] rendered in
                guard let self else { return }
                self.coordinator.useRegisteredAsset(rendered)
                self.pinWindowManager.show(asset: rendered)
                Task { await self.refreshHistory() }
            },
            onCompleted: { [weak self] updated in
                guard let self else { return }
                self.coordinator.useRegisteredAsset(updated)
                self.pinWindowManager.update(assetID: originalAssetID, with: updated)
                self.resultToolbar.show(asset: updated)
                Task { await self.refreshHistory() }
            }
        )
        blurEditor = editor
        editor.show(asset: asset)
    }

    @objc private func openSettings() {
        showSettings(tab: nil)
    }

    @objc private func openHotKeys() { showSettings(tab: .hotKeys) }

    private func showSettings(tab: SettingsTab?) {
        settingsWindow.show(tab: tab)
    }

    @objc private func showPermissionGuide() {
        permissionGuide.show()
    }

    @objc private func terminate() {
        NSApp.terminate(nil)
    }

    private func makeStatusItemImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        image.isTemplate = true
        image.lockFocus()
        defer { image.unlockFocus() }

        let outer = NSBezierPath(
            roundedRect: NSRect(x: 1, y: 1, width: 16, height: 16),
            xRadius: 3.8,
            yRadius: 3.8
        )
        NSColor.black.setFill()
        outer.fill()

        let opening = NSBezierPath()
        opening.move(to: NSPoint(x: 12.1, y: 14.0))
        opening.line(to: NSPoint(x: 6.4, y: 14.0))
        opening.curve(to: NSPoint(x: 4.2, y: 11.8), controlPoint1: NSPoint(x: 4.2, y: 13.1), controlPoint2: NSPoint(x: 4.2, y: 12.5))
        opening.line(to: NSPoint(x: 4.2, y: 6.2))
        opening.curve(to: NSPoint(x: 6.4, y: 4.0), controlPoint1: NSPoint(x: 4.2, y: 4.8), controlPoint2: NSPoint(x: 5.0, y: 4.0))
        opening.line(to: NSPoint(x: 11.8, y: 4.0))
        opening.curve(to: NSPoint(x: 14.0, y: 6.2), controlPoint1: NSPoint(x: 13.0, y: 4.0), controlPoint2: NSPoint(x: 14.0, y: 4.8))
        opening.line(to: NSPoint(x: 14.0, y: 9.8))
        opening.lineWidth = 2.2
        opening.lineCapStyle = .round
        opening.lineJoinStyle = .round
        NSGraphicsContext.current?.compositingOperation = .clear
        opening.stroke()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        return image
    }
}
