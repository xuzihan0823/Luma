import AppKit
import CoreGraphics
import LumaCore

@main
@MainActor
final class LumaAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static func main() {
        L10n.use(InterfaceLanguage.load())
        let indexing = CommandLine.arguments.dropFirst().elementsEqual([VisionWorker.indexArgument])
        if indexing || CommandLine.arguments.dropFirst().elementsEqual([VisionWorker.argument]) {
            DispatchQueue.global(qos: indexing ? .utility : .userInitiated).async {
                VisionWorker.serve()
                exit(EXIT_SUCCESS)
            }
            dispatchMain()
        }
        if CommandLine.arguments.dropFirst().elementsEqual([VisionOCRService.prepareArgument]) {
            do { try VisionOCRService.prepareModels() } catch { exit(EXIT_FAILURE) }
            return
        }
        let application = NSApplication.shared
        let delegate = LumaAppDelegate()
        application.delegate = delegate
        application.run()
    }

    private var statusItem: NSStatusItem!
    private var coordinator: CaptureCoordinator!
    private var assetStore: AssetStore!
    let clipboardSettings: ClipboardSettings
    private var clipboard: ClipboardController?
    private var recoveryTask: Task<Void, Never>?

    override convenience init() {
        self.init(clipboardSettings: ClipboardSettings())
    }

    init(clipboardSettings: ClipboardSettings) {
        self.clipboardSettings = clipboardSettings
        super.init()
    }

    private lazy var recordingSettings = RecordingSettings()
    private lazy var recording = RecordingCoordinator(
        settings: recordingSettings,
        permission: { [weak self] in self?.permissionGuide.show() },
        report: { [weak self] message in
            self?.resultActions.showError(title: L10n.text("屏幕录制"), message: message)
        },
        activity: { [weak self] active in
            self?.statusItem.button?.title = active ? " ●" : ""
        },
        onOpenSettings: { [weak self] in self?.showSettings(tab: .recording) }
    )
    private var blurEditor: BlurEditorWindowController?
    private var pendingLongCaptureAction: LongCaptureCompletionAction = .preview
    private lazy var historyPanel = CaptureHistoryPanelController(
        store: assetStore, copy: resultActions.copyImage, save: resultActions.saveImage,
        onAction: { [weak self] asset, action in self?.reuseImage(asset, action) },
        onDelete: { [weak self] ids in try await self?.deleteHistory(ids) ?? [] }
    )
    private var historyTask: Task<Void, Never>?
    private var screenParametersObserver: NSObjectProtocol?
    private lazy var historyRetention = HistoryRetention(onChange: { [weak self] in
        Task { await self?.refreshHistory(cleanup: true) }
    })
    private static let retentionStartKey = "ClipForge.historyRetentionStart"
    private let firstRun = FirstRunProgress()
    private lazy var guide = SpotlightGuide()
    private var guideStep: GuideStep?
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
    private let accessReminder = ScreenAccessReminder()
    private let permissionWarning = NSMenuItem(
        title: "", action: #selector(openPermissionGuide), keyEquivalent: ""
    )
    private lazy var permissionGuide = PermissionGuideController(
        hotKeyPreferencesProvider: { [weak self] in
            self?.hotKeyManager.preferences ?? .defaults
        },
        onAccessChecked: { [weak self] authorized in
            self?.observeScreenAccess(authorized, guideVisible: true)
        }
    )
    private lazy var settingsWindow: SettingsWindowController = {
        let controller = SettingsWindowController(
            hotKeyManager: hotKeyManager,
            historyRetention: historyRetention,
            recordingSettings: recordingSettings,
            clipboardSettings: clipboardSettings,
            onTranslationSettingsChanged: { [weak self] in
                self?.resultActions.refreshTranslationSettings()
            }
        )
        controller.onInterfaceLanguageChanged = { [weak self] in self?.refreshMenus() }
        return controller
    }()
    private lazy var resultToolbar = CaptureResultToolbarController(
        pinWindowManager: pinWindowManager,
        resultActions: resultActions,
        onBlur: { [weak self] asset in self?.openBlurEditor(for: asset) }
    )

    func applicationWillFinishLaunching(_ notification: Notification) {
        VisionOCRService.warmUp()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FeatureGuide.automaticDefaults = .standard
        let assetRoot = AssetStore.defaultRootURL
        let store = AssetStore(rootURL: assetRoot)
        assetStore = store
        let provider = ScreenCaptureProvider(
            assetDirectory: assetRoot,
            showRegionHint: { [weak self] in self?.guideStep == .selecting },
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
            case .screenRecording:
                self.showRecording()
            case .clipboard:
                self.showHistorySearch()
            }
        }
        hotKeyManager.onRegistrationFailure = { command in
            NSLog("Luma 热键注册失败: \(command)")
        }
        hotKeyManager.onAvailabilityChanged = { [weak self] in
            guard let self else { return }
            let keys = self.hotKeyManager.unavailable.map { self.hotKeyManager.preferences.option(for: $0).displayName }
            self.shortcutWarning.isHidden = keys.isEmpty
            self.shortcutWarning.title = L10n.text("快捷键不可用：\(keys.joined(separator: L10n.text("、")))，点此更改…")
        }
        hotKeyManager.registerDefaults()

        NSApp.setActivationPolicy(.accessory)
        installStandardEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = makeStatusItemImage()
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "Luma"
        statusItem.menu = makeMenu()
        clipboardSettings.onChange = { [weak self] in
            guard let self else { return }
            if !self.clipboardSettings.recovery {
                self.recoveryTask?.cancel()
                self.recoveryTask = nil
            }
            self.configureClipboard()
            self.refreshMenus()
        }
        clipboardSettings.onLimitsChanged = { [weak self] in
            Task { await self?.clipboard?.apply(.trim) }
        }
        configureClipboard()
        let existingInstall = UserDefaults.standard.object(forKey: Self.retentionStartKey) != nil
        if !existingInstall {
            UserDefaults.standard.set(Date(), forKey: Self.retentionStartKey)
        }
        historyTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshHistory(cleanup: true)
                do { try await Task.sleep(for: .seconds(3600)) } catch { break }
            }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(recheckScreenAccess),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(leftSystemSettings(_:)),
                              name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        let authorized = CGPreflightScreenCaptureAccess()
        observeScreenAccess(authorized)
        if firstRun.shouldStart(existingInstall: existingInstall, authorized: authorized) {
            startGuide()
        } else if accessReminder.shouldPresentOnLaunch(authorized: authorized, progress: firstRun.status) {
            permissionGuide.show()
        }

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recording.displayChanged()
                await ScreenCaptureProvider.invalidateDisplayFilterCache()
                await ScreenCaptureProvider.warmUpDisplayFilterCache()
            }
        }

        recording.checkForInterruptedRecordings()
        Task {
            await ScreenCaptureProvider.warmUpDisplayFilterCache()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        VisionOCRService.stopWarmUp()
        if guideStep != nil { guide.hide() }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        recoveryTask?.cancel()
        clipboard?.stop()
        historyTask?.cancel()
        hotKeyManager.stop()
    }

    private func refreshMenus() {
        installStandardEditMenu()
        statusItem.menu?.removeAllItems()
        statusItem.menu = makeMenu()
        hotKeyManager.onAvailabilityChanged?()
        recheckScreenAccess()
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        permissionWarning.title = L10n.text("屏幕录制权限未开启，点此设置…")
        permissionWarning.isHidden = true
        permissionWarning.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        menu.addItem(permissionWarning)
        menu.addItem(NSMenuItem(title: L10n.text("区域截图"), action: #selector(captureRegion), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.text("全屏截图"), action: #selector(captureDisplay), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.text("窗口截图"), action: #selector(captureWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.text("滚动长截图"), action: #selector(captureLong), keyEquivalent: ""))
        menu.addItem(withTitle: L10n.text("屏幕录制…"), action: #selector(showRecording), keyEquivalent: "")
        menu.addItem(withTitle: L10n.text("暂停录制"), action: #selector(pauseRecording), keyEquivalent: "")
        menu.addItem(withTitle: L10n.text("停止并保存录制"), action: #selector(stopRecording), keyEquivalent: "")
        menu.addItem(withTitle: L10n.text("恢复未完成的录屏…"), action: #selector(recoverRecording), keyEquivalent: "")
        menu.addItem(shortcutWarning)
        menu.addItem(withTitle: L10n.text("截图历史…"), action: #selector(showHistoryPanel), keyEquivalent: "")
        if let searchTitle = clipboardSettings.searchMenuTitle {
            menu.addItem(withTitle: searchTitle, action: #selector(showHistorySearch), keyEquivalent: "")
        }
        if clipboardSettings.recovery {
            menu.addItem(withTitle: L10n.text("一键恢复剪贴板接力"), action: #selector(recoverHandoff), keyEquivalent: "")
        }
        menu.addItem(NSMenuItem(title: L10n.text("使用引导…"), action: #selector(startGuide), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L10n.text("设置…"), action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: L10n.text("退出 Luma"), action: #selector(terminate), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
            if item.keyEquivalent.isEmpty == false {
                item.keyEquivalentModifierMask = [.command]
            }
        }
        return menu
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        recheckScreenAccess()
    }

    @objc private func leftSystemSettings(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == SystemSettingsWindowTracker.bundleIdentifier else { return }
        recheckScreenAccess()
    }

    @objc private func recheckScreenAccess() {
        guard statusItem != nil else { return }
        observeScreenAccess(CGPreflightScreenCaptureAccess())
    }

    private func observeScreenAccess(_ authorized: Bool, guideVisible: Bool = false) {
        accessReminder.record(authorized: authorized, guideVisible: guideVisible)
        updatePermissionIndicator(authorized: authorized)
    }

    func updatePermissionIndicator(authorized: Bool) {
        guard permissionWarning.isHidden != authorized else { return }
        permissionWarning.isHidden = authorized
        // Leave the recording marker in the button title untouched.
        guard let button = statusItem?.button else { return }
        let label = authorized ? "Luma" : L10n.text("Luma · 屏幕录制权限未开启")
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.image = authorized ? makeStatusItemImage()
            : NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: label)
    }

    @objc private func openPermissionGuide() {
        permissionGuide.show()
    }

    func menuWillOpen(_ menu: NSMenu) {
        recheckScreenAccess()
        FeatureGuide.current?.dismiss()
        if guideStep == .menu { exitGuide() }
        for item in menu.items {
            switch item.action {
            case #selector(showRecording):
                item.title = recording.busy ? L10n.text("显示录制控制条") : L10n.text("屏幕录制…")
            case #selector(recoverRecording):
                item.isHidden = recording.busy
            case #selector(pauseRecording):
                item.isHidden = !recording.canToggle
                item.title = recording.phase == .paused ? L10n.text("继续录制") : L10n.text("暂停录制")
            case #selector(stopRecording):
                item.isHidden = !recording.canStop
                item.title = recording.phase == .countdown ? L10n.text("取消倒计时") : L10n.text("停止并保存录制")
            default: break
            }
        }
    }

    private func installStandardEditMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: L10n.text("编辑"), action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: L10n.text("编辑"))
        editMenu.addItem(withTitle: L10n.text("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: L10n.text("重做"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: L10n.text("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.text("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.text("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.text("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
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

    @objc private func showRecording() {
        switch coordinator.state {
        case .checkingPermission, .selecting, .capturing, .processing: return
        default: break
        }
        if guideStep != nil { exitGuide() }
        recording.show()
    }

    @objc private func pauseRecording() { recording.togglePause() }
    @objc private func recoverRecording() { recording.showRecordingRecovery() }
    @objc private func stopRecording() { recording.stop() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        recording.requestQuit()
    }

    private func performCapture(_ command: CaptureCommand) async {
        guard !recording.busy else { recording.show(); return }
        Task { await VisionWorker.ocr.prepareForCapture() }
        recording.dismissSetup()
        FeatureGuide.current?.dismiss()
        let guided = guideStep == .shortcuts && command == .region
        if guided {
            guard prepareTrialCapture() else { return }
        } else if guideStep != nil, guideStep != .selecting {
            exitGuide()
        }
        guard let asset = await coordinator.start(command) else {
            if guided, guideStep == .selecting {
                guideStep = nil
                if coordinator.lastError == .permissionDenied {
                    requestGuidePermission()
                    return
                }
                if coordinator.lastError == .cancelled {
                    showShortcutGuide(message: L10n.text("已取消截图。点「保存并试截」重新框选，也可以按 Esc 退出引导。"))
                    return
                }
            }
            if command == .longCapture, coordinator.lastError != .busy { pendingLongCaptureAction = .preview }
            switch coordinator.lastError {
            case .permissionDenied: permissionGuide.show()
            case .busy, .cancelled, nil: break
            case let .unavailable(message): resultActions.showError(title: L10n.text("截图失败"), message: message)
            }
            return
        }
        let action = command == .longCapture ? pendingLongCaptureAction : .preview
        pendingLongCaptureAction = .preview
        // The history view can generate a missing thumbnail on demand. Let a first
        // OCR request finish before starting any speculative PNG decoding.
        Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, let store = self.assetStore, !Task.isCancelled else { return }
            await self.resultActions.ocrTask?.value
            await self.resultActions.translationPreparationTask?.value
            guard !Task.isCancelled, !self.recording.busy else { return }
            _ = await HistoryThumbnailCache.shared.image(for: asset, store: store)
        }
        switch action {
        case .preview: resultToolbar.show(asset: asset, onboarding: guided && guideStep == .selecting)
        case .copy: await resultActions.copyImage(asset: asset)
        case .save: await resultActions.saveImage(asset: asset)
        case .pin: pinWindowManager.show(asset: asset)
        case .ocr: resultActions.recognizeText(asset: asset)
        case .translate: resultActions.translateImage(asset: asset)
        }
        if guided, guideStep == .selecting {
            firstRun.mark(.completed)
            if resultToolbar.activeAssetID == asset.id {
                showResultGuide()
            } else {
                exitGuide()
            }
        }
        await refreshHistory()
    }

    // A manual deletion explicitly targets the history selection. All other uses stay protected.
    private var assetsInUse: Set<UUID> {
        var active = pinWindowManager.activeAssetIDs.union(resultActions.activeTextAssets).union(resultActions.activeExportAssets)
        if let id = blurEditor?.activeAssetID { active.insert(id) }
        if let id = resultToolbar.activeAssetID { active.insert(id) }
        return active
    }

    private func deleteHistory(_ ids: Set<UUID>) async throws -> Set<UUID> {
        let removed = try await assetStore.remove(ids, keeping: assetsInUse)
        clipboard?.screenshotsChanged()
        resultActions.forgetRemovedSources(removed)
        await coordinator.restoreLatest(removing: removed)
        return removed
    }

    private func refreshHistory(cleanup: Bool = false) async {
        var removed = Set<UUID>()
        let retentionDays = historyRetention.days
        if cleanup && retentionDays > 0 {
            let active = assetsInUse.union(historyPanel.activeAssetIDs)
            let start = UserDefaults.standard.object(forKey: Self.retentionStartKey) as? Date ?? .now
            let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86400)
            do {
                removed = try await assetStore.prune(since: start, before: cutoff, keeping: active)
            } catch {
                resultActions.showError(title: L10n.text("清理截图历史失败"), message: error.localizedDescription)
            }
        }
        clipboard?.screenshotsChanged()
        resultActions.forgetRemovedSources(removed)
        await coordinator.restoreLatest(removing: removed)
        historyPanel.refreshIfOpen()
    }

    @objc private func showHistoryPanel() {
        historyPanel.show()
    }

    private func openBlurEditor(for asset: CaptureAsset) {
        guard blurEditor?.canReplace(with: asset.id) != false else { return }
        blurEditor?.close()
        let originalAssetID = asset.id
        let editor = BlurEditorWindowController(
            assetStore: assetStore,
            resultActions: resultActions,
            onHistoryChanged: { [weak self] in Task { await self?.refreshHistory() } },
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
        editor.onClose = { [weak self] closed in
            if self?.blurEditor === closed { self?.blurEditor = nil }
        }
        blurEditor = editor
        editor.show(asset: asset)
    }

    private func reuseImage(_ asset: CaptureAsset, _ action: HistoryReuseAction) {
        switch action {
        case .ocr: resultActions.recognizeText(asset: asset)
        case .translate: resultActions.translateImage(asset: asset)
        case .pin: pinWindowManager.show(asset: asset)
        case .blur: openBlurEditor(for: asset)
        }
    }

    private func configureClipboard() {
        hotKeyManager.setClipboardEnabled(clipboardSettings.searchAvailable)
        if let clipboard, clipboard.monitoring == clipboardSettings.history {
            clipboard.applyImageSearchSetting()
            return
        }
        clipboard?.stop()
        let controller = ClipboardController(settings: clipboardSettings, store: assetStore)
        controller.foregroundBusy = { [weak self] in
            guard let self else { return true }
            switch self.coordinator.state {
            case .idle, .ready, .failed: break
            default: return true
            }
            return self.recording.busy || self.resultActions.ocrTask != nil
                || self.resultActions.translationPreparationTask != nil || VisionOCRService.isPreparingModels
        }
        controller.onShowScreenshotHistory = { [weak self] in self?.showHistoryPanel() }
        controller.copyScreenshot = resultActions.copyImage
        controller.reuseScreenshot = { [weak self] asset, action in self?.reuseImage(asset, action) }
        controller.protectedSources = { [weak self] in self?.resultActions.redactionSources ?? [] }
        clipboardSettings.historyController = controller
        controller.onImage = { [weak self] data, action in
            guard let self else { return }
            let asset = try await self.assetStore.importClipboardImage(data)
            try Task.checkCancellation()
            self.reuseImage(asset, action)
            self.historyPanel.refreshIfOpen()
            self.clipboard?.screenshotsChanged()
        }
        let replacing = clipboard != nil
        clipboard = controller
        controller.start()
        // Launch synchronizes after the first retention sweep.
        if replacing { controller.screenshotsChanged() }
    }

    @objc private func showHistorySearch() {
        clipboard?.show()
    }

    @objc private func recoverHandoff() {
        guard clipboardSettings.recovery, recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            guard let result = try? await HandoffRecovery().run(), !Task.isCancelled,
                  let self, self.clipboardSettings.recovery else { return }
            self.recoveryTask = nil
            let alert = NSAlert()
            alert.alertStyle = result == .restarted ? .informational : .warning
            alert.messageText = L10n.text("一键恢复剪贴板接力")
            alert.informativeText = result.message
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func openSettings() {
        showSettings(tab: nil)
    }

    @objc private func openHotKeys() { showSettings(tab: .hotKeys) }

    private func showSettings(tab: SettingsTab?) {
        if guideStep != nil { exitGuide() }
        settingsWindow.show(tab: tab)
        settingsWindow.viewModel.guide.showOnce()
    }

    @objc private func terminate() {
        NSApp.terminate(nil)
    }

    // MARK: - First run

    @objc private func startGuide() {
        switch coordinator.state {
        case .checkingPermission, .selecting, .capturing, .processing: return
        default: break
        }
        if guideStep != nil { exitGuide() }
        if CGPreflightScreenCaptureAccess() {
            showShortcutGuide()
        } else {
            requestGuidePermission()
        }
    }

    private func requestGuidePermission() {
        firstRun.mark(.waitingForPermission)
        permissionGuide.show(
            onReady: { [weak self] in self?.showShortcutGuide() },
            onLater: { [weak self] in self?.firstRun.mark(.deferred) }
        )
    }

    private func exitGuide() {
        if guideStep == .shortcuts { firstRun.mark(.skipped) }
        if guideStep == .translation { settingsWindow.viewModel.onGuidedTranslationSaved = nil }
        guideStep = nil
        resultToolbar.onTourAction = nil
        guide.hide()
    }

    private func showShortcutGuide(message: String? = nil) {
        guideStep = .shortcuts
        settingsWindow.show(tab: .hotKeys, above: resultToolbar.previewWindow)
        let model = settingsWindow.viewModel
        let text = L10n.text("点「录入」后按下区域截图组合键，也可以沿用当前设置。开始后，单击截取高亮窗口，或拖动框选区域。")
        guide.show(.shortcuts, target: { [weak self] in
            guard let settings = self?.settingsWindow, settings.viewModel.selectedTab == .hotKeys else { return nil }
            return settings.viewModel.regionPicker ?? settings.window?.contentView
        }, message: message ?? model.hotKeyStatus?.message ?? text,
        next: { [weak self] in self?.captureRegion() }, translate: {}, skip: { [weak self] in self?.exitGuide() })
    }

    private func prepareTrialCapture() -> Bool {
        let model = settingsWindow.viewModel
        if model.currentHotKeys != hotKeyManager.preferences {
            model.saveHotKeys()
            if let feedback = model.hotKeyStatus, feedback.isError {
                showShortcutGuide(message: feedback.message)
                return false
            }
        }
        guideStep = .selecting
        guide.hide()
        settingsWindow.window?.close()
        return true
    }

    private func showResultGuide() {
        guideStep = .result
        resultToolbar.onTourAction = { [weak self] action in
            if action == .copy { self?.showMenuGuide() } else { self?.exitGuide() }
        }
        guide.show(.result, target: { [weak self] in self?.resultToolbar.toolbarAnchor },
            message: L10n.text("点「复制」或按 ⌘C 复制截图。想翻译图片里的文字，可以先设置翻译服务，再点「翻译」。"),
            next: { [weak self] in self?.showMenuGuide() },
            translate: { [weak self] in self?.showTranslationGuide() },
            skip: { [weak self] in self?.exitGuide() })
    }

    private func showMenuGuide() {
        guideStep = .menu
        resultToolbar.onTourAction = nil
        guide.show(.menu, target: { [weak self] in self?.statusItem.button },
            message: L10n.text("点这里截图、查看历史或修改设置。各窗口的问号可以重看操作引导，贴图请点右键。"),
            next: { [weak self] in self?.exitGuide() },
            translate: { [weak self] in self?.showTranslationGuide() },
            skip: { [weak self] in self?.exitGuide() })
    }

    private func showTranslationGuide() {
        guideStep = .translation
        resultToolbar.onTourAction = nil
        settingsWindow.show(tab: .translation, above: resultToolbar.previewWindow)
        settingsWindow.viewModel.onGuidedTranslationSaved = { [weak self] in
            self?.settingsWindow.window?.close()
            self?.showMenuGuide()
        }
        let hint = ConfiguredTranslationService.isAppleTranslationAvailable
            ? L10n.text("Apple 翻译需下载语言包。也可选第三方服务，填入密钥后点「测试翻译」，确认后保存。")
            : L10n.text("请选择第三方服务并填写密钥。点「测试翻译」发送示例文字，确认后保存。")
        guide.show(.translation, target: { [weak self] in
            guard let settings = self?.settingsWindow, settings.viewModel.selectedTab == .translation else { return nil }
            return settings.viewModel.providerPicker ?? settings.window?.contentView
        }, message: hint, next: { [weak self] in self?.guide.hide() },
        translate: {}, skip: { [weak self] in self?.exitGuide() })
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
