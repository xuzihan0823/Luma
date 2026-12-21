import AppKit
import CoreGraphics
import ClipForgeCore

@main
@MainActor
final class ClipForgeAppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let application = NSApplication.shared
        let delegate = ClipForgeAppDelegate()
        application.delegate = delegate
        application.run()
    }

    private var statusItem: NSStatusItem!
    private var coordinator: CaptureCoordinator!
    private let pinWindowManager = PinWindowManager()
    private let resultActions = ResultActions()
    private let hotKeyManager = GlobalHotKeyManager()
    private let permissionGuide = PermissionGuideController()
    private lazy var hotKeySettings = HotKeySettingsController(manager: hotKeyManager)
    private lazy var resultToolbar = CaptureResultToolbarController(
        pinWindowManager: pinWindowManager,
        resultActions: resultActions
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let assetRoot = AssetStore.defaultRootURL
        let store = AssetStore(rootURL: assetRoot)
        coordinator = CaptureCoordinator(provider: ScreenCaptureProvider(assetDirectory: assetRoot), assetStore: store)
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
        hotKeyManager.registerDefaults()

        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "⌘"
        statusItem.menu = makeMenu()

        if !CGPreflightScreenCaptureAccess(),
           !UserDefaults.standard.bool(forKey: PermissionGuideController.didShowUserDefaultsKey) {
            permissionGuide.show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.stop()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "区域截图", action: #selector(captureRegion), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "全屏截图", action: #selector(captureDisplay), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "窗口截图", action: #selector(captureWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "手动长截图", action: #selector(captureLong), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "最近截图做贴纸", action: #selector(pinLatest), keyEquivalent: "p"))
        menu.addItem(NSMenuItem(title: "复制最近截图", action: #selector(copyLatest), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: "保存最近截图", action: #selector(saveLatest), keyEquivalent: "s"))
        menu.addItem(NSMenuItem(title: "提取最近截图文字", action: #selector(ocrLatest), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "屏幕录制权限设置…", action: #selector(showPermissionGuide), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "设置快捷键…", action: #selector(showHotKeySettings), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出 ClipForge", action: #selector(terminate), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
            if item.keyEquivalent.isEmpty == false {
                item.keyEquivalentModifierMask = [.command, .shift]
            }
        }
        return menu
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
        await coordinator.start(command)
        if coordinator.requiresPermissionGuide {
            permissionGuide.show()
            return
        }
        if let asset = coordinator.latestAsset {
            resultToolbar.show(asset: asset)
        }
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

    @objc private func showHotKeySettings() {
        hotKeySettings.show()
    }

    @objc private func showPermissionGuide() {
        permissionGuide.show()
    }

    @objc private func terminate() {
        NSApp.terminate(nil)
    }
}
