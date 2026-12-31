import AppKit
import CoreGraphics
import SwiftUI
import LumaCore

/// Remember a successful check until a subsequent denial is actually shown.
/// A passive menu warning must not consume the next launch reminder.
@MainActor
struct ScreenAccessReminder {
    private let defaults: UserDefaults
    private let key = "ClipForge.screenAccessGrantedSinceGuide"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func record(authorized: Bool, guideVisible: Bool = false) {
        guard authorized || guideVisible else { return }
        if defaults.object(forKey: key) as? Bool != authorized {
            defaults.set(authorized, forKey: key)
        }
    }

    func shouldPresentOnLaunch(authorized: Bool, progress: FirstRunProgress.Status?) -> Bool {
        guard !authorized else { return false }
        if let granted = defaults.object(forKey: key) as? Bool { return granted }
        // Migrate older installations without treating “稍后设置” as an access loss.
        switch progress {
        case .completed, .skipped: return true
        case .waitingForPermission, .deferred: return false
        case nil: return !defaults.bool(forKey: PermissionGuideController.didShowUserDefaultsKey)
        }
    }
}

@MainActor
final class PermissionGuideController: NSObject, NSWindowDelegate {
    static let didShowUserDefaultsKey = "ClipForge.didShowScreenRecordingPermissionGuide"

    private let hotKeyPreferencesProvider: () -> HotKeyPreferences
    private let viewModel: PermissionGuideViewModel
    private let onAccessChecked: (Bool) -> Void

    private var onboardingPanel: NSPanel?
    private var dragHudPanel: NSPanel?
    private var permissionPollTimer: Timer?
    private var settingsTrackTimer: Timer?
    private var didObserveSettingsWindow = false
    private var missingSettingsWindowTicks = 0
    private var isDraggingHUDManually = false
    private var onReady: (() -> Void)?
    private var onLater: (() -> Void)?

    init(
        hotKeyPreferencesProvider: @escaping () -> HotKeyPreferences = { HotKeyPreferences.load() },
        onAccessChecked: @escaping (Bool) -> Void = { _ in }
    ) {
        self.hotKeyPreferencesProvider = hotKeyPreferencesProvider
        self.onAccessChecked = onAccessChecked
        self.viewModel = PermissionGuideViewModel()
        super.init()

        viewModel.onOpenSettings = { [weak self] in
            self?.openSettingsAndEnterDragHUD()
        }
        viewModel.onRecheck = { [weak self] in
            self?.recheckPermission()
        }
        viewModel.onRelaunch = { [weak self] in
            self?.relaunchApp()
        }
        viewModel.onDismiss = { [weak self] in
            let later = self?.onLater
            self?.dismissAll()
            later?()
        }
        viewModel.onStart = { [weak self] in
            let ready = self?.onReady
            self?.dismissAll()
            ready?()
        }
        viewModel.onBackFromHUD = { [weak self] in
            self?.returnFromHUDToMainGuide()
        }
        viewModel.onDragCompleted = { [weak self] accepted in
            self?.handleDragCompleted(accepted: accepted)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleAppDidBecomeActive() {
        if onboardingPanel?.isVisible == true || dragHudPanel?.isVisible == true {
            refreshPermissionState()
        }
    }

    func show(onReady: (() -> Void)? = nil, onLater: (() -> Void)? = nil) {
        if onReady == nil {
            if let hud = dragHudPanel, hud.isVisible { hud.orderFrontRegardless(); return }
            if let panel = onboardingPanel, panel.isVisible {
                refreshPermissionState()
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
        }
        self.onReady = onReady
        self.onLater = onLater
        viewModel.startsTour = onReady != nil
        UserDefaults.standard.set(true, forKey: Self.didShowUserDefaultsKey)
        viewModel.hotKeys = hotKeyPreferencesProvider()
        refreshPermissionState()

        hideDragHUD()
        let panel = makeOnboardingPanelIfNeeded()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPermissionPolling()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshPermissionState()
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSPanel) === onboardingPanel, dragHudPanel?.isVisible != true {
            stopPermissionPolling()
            onLater?()
            onReady = nil
            onLater = nil
        }
    }

    // MARK: - Actions

    private func openSettingsAndEnterDragHUD() {
        viewModel.errorMessage = nil

        // Opening the system settings must stay non-blocking. A synchronous
        // system permission request here can block the AppKit main thread
        // while macOS waits for the user to change the permission, which makes
        // the guide appear frozen.
        viewModel.didRequestPermission = true

        if CGPreflightScreenCaptureAccess() {
            refreshPermissionState()
            return
        }

        viewModel.didOpenSettings = true
        guard openSystemSettings() else {
            viewModel.status = .checkFailed
            viewModel.errorMessage = L10n.text("无法自动打开系统设置。请在系统设置的“隐私与安全性 → 屏幕录制”中添加 \(viewModel.appName)。")
            return
        }

        refreshPermissionState()
        showDragHUD()
    }

    private func recheckPermission() {
        viewModel.errorMessage = nil
        refreshPermissionState()
    }

    private func handleDragCompleted(accepted: Bool) {
        viewModel.didAttemptDrag = true
        if accepted {
            viewModel.hudHintOverride = L10n.text("已拖入列表。如果开关已打开但仍未自动通过，可点击右侧“重启生效”。")
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            self?.refreshPermissionState()
        }
    }

    private func returnFromHUDToMainGuide() {
        hideDragHUD()
        viewModel.hotKeys = hotKeyPreferencesProvider()
        refreshPermissionState()
        let panel = makeOnboardingPanelIfNeeded()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPermissionPolling()
    }

    private func dismissAll() {
        onReady = nil
        onLater = nil
        hideDragHUD()
        onboardingPanel?.orderOut(nil)
        stopPermissionPolling()
    }

    private func relaunchApp() {
        let appURL = AppBundleLocator.draggableAppURL()
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            viewModel.errorMessage = L10n.text("未找到可重启的应用包，请手动退出并重新打开 \(viewModel.appName)。")
            return
        }

        let escapedPath = appURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.35; open -n '\(escapedPath)'"]
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            viewModel.errorMessage = L10n.text("自动重启失败，请从菜单栏退出后重新打开 \(viewModel.appName)。")
        }
    }

    // MARK: - Permission Polling & State

    private func refreshPermissionState() {
        let wasAuthorized = viewModel.status.isAuthorized
        let authorized = CGPreflightScreenCaptureAccess()
        onAccessChecked(authorized)
        if authorized {
            viewModel.status = .authorized
            viewModel.errorMessage = nil
            viewModel.hudHintOverride = nil
            if !wasAuthorized, dragHudPanel?.isVisible == true {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard let self, self.viewModel.status.isAuthorized, self.dragHudPanel?.isVisible == true else { return }
                    self.returnFromHUDToMainGuide()
                }
            }
        } else if viewModel.didOpenSettings || viewModel.didRequestPermission {
            viewModel.status = .needsRestart
        } else {
            viewModel.status = .denied
        }
    }

    private func startPermissionPolling() {
        guard permissionPollTimer == nil else { return }
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissionState()
            }
        }
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    // MARK: - Floating Skydive-Style Drag HUD

    private func showDragHUD() {
        onboardingPanel?.orderOut(nil)

        didObserveSettingsWindow = false
        missingSettingsWindowTicks = 0
        isDraggingHUDManually = false

        let hud = makeDragHUDPanelIfNeeded()
        updateDragHUDPosition(animated: false)
        hud.alphaValue = 0
        hud.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            hud.animator().alphaValue = 1
        }

        startPermissionPolling()
        startSettingsTracking()
    }

    private func hideDragHUD() {
        stopSettingsTracking()
        dragHudPanel?.orderOut(nil)
    }

    private func startSettingsTracking() {
        stopSettingsTracking()
        settingsTrackTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.trackSystemSettingsWindow()
            }
        }
    }

    private func stopSettingsTracking() {
        settingsTrackTimer?.invalidate()
        settingsTrackTimer = nil
    }

    private func trackSystemSettingsWindow() {
        guard let hud = dragHudPanel, hud.isVisible else {
            stopSettingsTracking()
            return
        }

        if let settingsFrame = SystemSettingsWindowTracker.systemSettingsWindowFrame() {
            didObserveSettingsWindow = true
            missingSettingsWindowTicks = 0
            if !viewModel.isDraggingAppTile && !isDraggingHUDManually {
                updateDragHUDPosition(settingsFrame: settingsFrame, animated: true)
            }
        } else if didObserveSettingsWindow {
            missingSettingsWindowTicks += 1
            // If System Settings was closed by the user (~1.5s gone), smoothly return to the main guide.
            if missingSettingsWindowTicks >= 10 || !SystemSettingsWindowTracker.isSystemSettingsRunning {
                returnFromHUDToMainGuide()
            }
        }
    }

    private func updateDragHUDPosition(settingsFrame: CGRect? = nil, animated: Bool) {
        guard let hud = dragHudPanel else { return }
        let resolvedSettings = settingsFrame ?? SystemSettingsWindowTracker.systemSettingsWindowFrame()
        let targetFrame = SystemSettingsWindowTracker.anchoredHUDFrame(
            for: resolvedSettings,
            hudHeight: Self.dragHUDHeight
        )

        let delta = abs(hud.frame.origin.x - targetFrame.origin.x)
            + abs(hud.frame.origin.y - targetFrame.origin.y)
            + abs(hud.frame.width - targetFrame.width)
        guard delta > 1.5 else { return }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                hud.animator().setFrame(targetFrame, display: true)
            }
        } else {
            hud.setFrame(targetFrame, display: true)
        }
    }

    // MARK: - Panels Construction

    private static let dragHUDHeight: CGFloat = 132

    private func makeOnboardingPanelIfNeeded() -> NSPanel {
        if let onboardingPanel { return onboardingPanel }

        let panel: NSPanel
        let hostingView = NSHostingView(rootView: OnboardingMainView(viewModel: viewModel))
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = CGRect(x: 0, y: 0, width: 472, height: 500)

        if #available(macOS 26.0, *) {
            // Borderless keyable panel lets NSGlassEffectView render true unobstructed Liquid Glass refraction
            // without an opaque NSThemeFrame backing layer behind it.
            let glassPanel = KeyableBorderlessPanel(
                contentRect: CGRect(x: 0, y: 0, width: 472, height: 500),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            glassPanel.hasShadow = true

            let glassView = NSGlassEffectView(frame: CGRect(x: 0, y: 0, width: 472, height: 500))
            glassView.style = .regular
            glassView.cornerRadius = 26
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = hostingView
            glassPanel.contentView = glassView
            panel = glassPanel
        } else {
            let legacyPanel = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: 472, height: 500),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            legacyPanel.title = viewModel.appName
            legacyPanel.titleVisibility = .hidden
            legacyPanel.titlebarAppearsTransparent = true
            legacyPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            legacyPanel.standardWindowButton(.zoomButton)?.isHidden = true
            legacyPanel.contentView = hostingView
            panel = legacyPanel
        }

        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.delegate = self
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.setContentSize(NSSize(width: 472, height: 500))

        self.onboardingPanel = panel
        return panel
    }

    private func makeDragHUDPanelIfNeeded() -> NSPanel {
        if let dragHudPanel { return dragHudPanel }

        let panel = NonActivatingFloatingPanel(
            contentRect: CGRect(x: 0, y: 0, width: 488, height: Self.dragHUDHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let hostingView = FirstMouseHostingView(rootView: SystemSettingsDragHUDView(viewModel: viewModel))
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = CGRect(x: 0, y: 0, width: 488, height: Self.dragHUDHeight)

        if #available(macOS 26.0, *) {
            let glassView = FirstMouseGlassEffectView(frame: CGRect(x: 0, y: 0, width: 488, height: Self.dragHUDHeight))
            glassView.style = .regular
            glassView.cornerRadius = 22
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = hostingView
            panel.contentView = glassView
        } else {
            panel.contentView = hostingView
        }
        panel.setContentSize(NSSize(width: 488, height: Self.dragHUDHeight))

        self.dragHudPanel = panel
        return panel
    }

    private func openSystemSettings() -> Bool {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security"
        ].compactMap(URL.init(string:))
        return urls.contains { NSWorkspace.shared.open($0) }
    }
}

// MARK: - Non-Activating Panel

private final class NonActivatingFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class KeyableBorderlessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@available(macOS 26.0, *)
private final class FirstMouseGlassEffectView: NSGlassEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - ViewModel

@MainActor
final class PermissionGuideViewModel: ObservableObject {
    @Published var startsTour = false
    var onStart: (() -> Void)?
    @Published var status: ScreenRecordingPermissionStatus = .unchecked
    @Published var errorMessage: String?
    @Published var didOpenSettings = false
    @Published var didRequestPermission = false
    @Published var didAttemptDrag = false
    @Published var isDraggingAppTile = false
    @Published var hudHintOverride: String?
    @Published var hotKeys: HotKeyPreferences = .defaults

    let appURL: URL = AppBundleLocator.draggableAppURL()
    let appName: String = AppBundleLocator.appDisplayName
    let appIcon: NSImage = AppBundleLocator.appIcon(size: 72)
    let hudAppIcon: NSImage = AppBundleLocator.appIcon(size: 32)

    var onOpenSettings: (() -> Void)?
    var onRecheck: (() -> Void)?
    var onRelaunch: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onBackFromHUD: (() -> Void)?
    var onDragCompleted: ((Bool) -> Void)?
}

// MARK: - Visual Effect Background

private struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    var emphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = emphasized
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
        nsView.isEmphasized = emphasized
    }
}

private enum OnboardingPalette {
    static let brandBlue = Color(red: 0.09, green: 0.48, blue: 0.98)
    static let skyBlue = Color(red: 0.28, green: 0.72, blue: 1.0)
}

private extension View {
    @ViewBuilder
    func lumaProminentButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .tint(OnboardingPalette.brandBlue)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .tint(OnboardingPalette.brandBlue)
        }
    }

    @ViewBuilder
    func lumaCircularGlassButtonBackground(isHovered: Bool, colorScheme: ColorScheme) -> some View {
        if #available(macOS 26.0, *) {
            self
                .glassEffect(.regular.interactive(), in: Circle())
        } else {
            self
                .background(
                    Circle()
                        .fill(
                            isHovered
                                ? (colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.09))
                                : (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.05))
                        )
                )
        }
    }
}

// MARK: - Stage 1: Main Onboarding Window

private struct OnboardingMainView: View {
    @ObservedObject var viewModel: PermissionGuideViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var closeHovered = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if #unavailable(macOS 26.0) {
                VisualEffectBackground(material: .windowBackground, blendingMode: .behindWindow)
                    .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                if viewModel.status.isAuthorized {
                    readyContent
                } else {
                    setupContent
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 38)
            .padding(.bottom, 26)

            if #available(macOS 26.0, *) {
                Button {
                    viewModel.onDismiss?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                .onHover { closeHovered = $0 }
                .padding(.top, 16)
                .padding(.trailing, 16)
                .help(L10n.text("关闭引导窗口"))
                .keyboardShortcut(.cancelAction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: viewModel.status)
    }

    private var setupContent: some View {
        VStack(spacing: 0) {
            // App icon hero
            Image(nsImage: viewModel.appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 72, height: 72)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 14, y: 6)
                .padding(.bottom, 16)

            // Heading & concise privacy promise
            Text(L10n.text("开启屏幕录制权限"))
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.bottom, 8)

            Text(L10n.text("\(viewModel.appName) 需要读取屏幕内容才能完成区域、窗口、全屏与长截图。所有截图仅保存在本机，不会自动上传。"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .padding(.bottom, 22)

            // Native grouped 2-step preview (shows how effortless the Skydive-style drag flow is)
            VStack(spacing: 0) {
                guideStepRow(
                    symbol: "gearshape.fill",
                    symbolColor: OnboardingPalette.brandBlue,
                    title: L10n.text("打开系统设置「屏幕录制」"),
                    detail: L10n.text("自动跳转至隐私与安全性列表，并在底部弹出辅助拖拽条")
                )

                Divider()
                    .padding(.leading, 46)

                guideStepRow(
                    symbol: "arrowshape.up.fill",
                    symbolColor: OnboardingPalette.brandBlue,
                    title: L10n.text("向上拖入 \(viewModel.appName) 或直接打开开关"),
                    detail: L10n.text("不必手动找安装包，拖入列表并启用后会自动检测生效")
                )
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06),
                        lineWidth: 1
                    )
            )
            .padding(.bottom, 16)

            // Contextual status banner when user already returned from System Settings or hit an error
            if let bannerMessage = contextualBannerText {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: viewModel.status == .checkFailed ? "exclamationmark.triangle.fill" : "arrow.clockwise.circle.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(viewModel.status == .checkFailed ? Color.orange : OnboardingPalette.brandBlue)
                        .padding(.top, 1)

                    Text(bannerMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            (viewModel.status == .checkFailed ? Color.orange : OnboardingPalette.brandBlue)
                                .opacity(colorScheme == .dark ? 0.16 : 0.08)
                        )
                )
                .padding(.bottom, 12)
            }

            Spacer(minLength: 8)

            // Primary CTA
            Button {
                viewModel.onOpenSettings?()
            } label: {
                HStack(spacing: 6) {
                    Text(viewModel.didOpenSettings ? L10n.text("重新打开系统设置") : L10n.text("前往系统设置授权"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 36)
            }
            .lumaProminentButtonStyle()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)

            // Quiet secondary row
            HStack(spacing: 16) {
                if viewModel.didOpenSettings || viewModel.didRequestPermission {
                    Button(L10n.text("重新检查")) {
                        viewModel.onRecheck?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)

                    Text("·")
                        .foregroundStyle(.quaternary)

                    Button(L10n.text("重启以生效")) {
                        viewModel.onRelaunch?()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(OnboardingPalette.brandBlue)

                    Text("·")
                        .foregroundStyle(.quaternary)
                }

                Button(L10n.text("稍后设置")) {
                    viewModel.onDismiss?()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            }
            .padding(.top, 12)
        }
    }

    private var readyContent: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: viewModel.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 72, height: 72)
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 14, y: 6)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white, Color(nsColor: .systemGreen))
                    .shadow(color: Color.black.opacity(0.18), radius: 4, y: 1)
                    .offset(x: 5, y: 4)
            }
            .padding(.bottom, 16)

            Text(L10n.text("\(viewModel.appName) 已就绪"))
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.bottom, 6)

            Text(L10n.text("屏幕录制权限已开启。随时使用快捷键或顶部菜单栏开始截图。"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 22)

            // Live hotkey reference table
            VStack(spacing: 0) {
                shortcutRow(title: L10n.text("区域截图"), command: .region)
                Divider().padding(.leading, 16)
                shortcutRow(title: L10n.text("全屏截图"), command: .display)
                Divider().padding(.leading, 16)
                shortcutRow(title: L10n.text("窗口截图"), command: .window)
                Divider().padding(.leading, 16)
                shortcutRow(title: L10n.text("手动长截图"), command: .longCapture)
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06),
                        lineWidth: 1
                    )
            )

            Spacer(minLength: 16)

            Button {
                viewModel.onStart?()
            } label: {
                Text(viewModel.startsTour ? L10n.text("设置快捷键并试截") : L10n.text("开始使用"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
            }
            .lumaProminentButtonStyle()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var contextualBannerText: String? {
        if let error = viewModel.errorMessage {
            return error
        }
        if viewModel.status == .needsRestart {
            return viewModel.status.message
        }
        return nil
    }

    private func guideStepRow(
        symbol: String,
        symbolColor: Color,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(symbolColor.opacity(colorScheme == .dark ? 0.22 : 0.12))
                    .frame(width: 28, height: 28)
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(symbolColor)
            }
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func shortcutRow(title: String, command: GlobalHotKeyCommand) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)

            Spacer()

            Text(viewModel.hotKeys.isEnabled(command) ? viewModel.hotKeys.option(for: command).displayName : L10n.text("已停用"))
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.85))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                            lineWidth: 0.75
                        )
                )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

// MARK: - Stage 2: Skydive-Style Floating Drag HUD over System Settings

private struct SystemSettingsDragHUDView: View {
    @ObservedObject var viewModel: PermissionGuideViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var arrowFloating = false
    @State private var backHovered = false

    var body: some View {
        ZStack {
            if #unavailable(macOS 26.0) {
                VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.04) : Color.white.opacity(0.50))
            }

            if viewModel.status.isAuthorized {
                authorizedHUDContent
            } else {
                dragInstructionContent
            }
        }
        .modifier(LegacyHUDSurfaceChromeModifier(colorScheme: colorScheme))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                arrowFloating = true
            }
        }
    }

    private var dragInstructionContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Top prompt bar with vivid upward arrow + bold guidance
            HStack(spacing: 10) {
                UpwardGuideArrowView()
                    .frame(width: 26, height: 28)
                    .offset(y: viewModel.isDraggingAppTile ? -4 : (arrowFloating ? -2.5 : 1.5))
                    .animation(.easeOut(duration: 0.2), value: viewModel.isDraggingAppTile)

                VStack(alignment: .leading, spacing: 2) {
                    Text(dragHeadlineAttributedString)
                        .font(.system(size: 13.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)

                    HStack(spacing: 8) {
                        Text(viewModel.hudHintOverride ?? L10n.text("若已在列表中，直接打开右侧开关即可"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if viewModel.didAttemptDrag || viewModel.didOpenSettings {
                            Button {
                                viewModel.onRelaunch?()
                            } label: {
                                Text(L10n.text("重启生效"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(OnboardingPalette.brandBlue)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.text("若已开启开关但系统未立即刷新状态，点击重启 \(viewModel.appName)"))
                        }
                    }
                }
            }
            .padding(.leading, 56)
            .padding(.trailing, 16)

            // Bottom row: Circular Back `<` button + Native Draggable App Tile
            HStack(spacing: 12) {
                Button {
                    viewModel.onBackFromHUD?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .lumaCircularGlassButtonBackground(isHovered: backHovered, colorScheme: colorScheme)
                }
                .buttonStyle(.plain)
                .onHover { backHovered = $0 }
                .help(L10n.text("返回 \(viewModel.appName) 引导窗口"))

                DraggableAppTile(
                    appURL: viewModel.appURL,
                    appName: viewModel.appName,
                    appIcon: viewModel.hudAppIcon,
                    onDragStateChanged: { dragging in
                        viewModel.isDraggingAppTile = dragging
                    },
                    onDragCompleted: { accepted in
                        viewModel.onDragCompleted?(accepted)
                    }
                )
                .frame(height: 46)
            }
            .padding(.horizontal, 14)
        }
        .padding(.vertical, 14)
    }

    private var dragHeadlineAttributedString: AttributedString {
        var result = AttributedString(L10n.text("拖动 "))
        result.foregroundColor = .secondary

        var appPart = AttributedString(viewModel.appName)
        appPart.font = .system(size: 13.5, weight: .semibold)
        appPart.foregroundColor = .primary
        result.append(appPart)

        var midPart = AttributedString(L10n.text(" 到上方列表中以允许 "))
        midPart.foregroundColor = .secondary
        result.append(midPart)

        var permPart = AttributedString(L10n.text("屏幕录制"))
        permPart.font = .system(size: 13.5, weight: .semibold)
        permPart.foregroundColor = .primary
        result.append(permPart)

        return result
    }

    private var authorizedHUDContent: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 32))
                .foregroundStyle(.white, Color(nsColor: .systemGreen))
                .shadow(color: Color.green.opacity(0.28), radius: 8, y: 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.text("已获得屏幕录制权限"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(L10n.text("\(viewModel.appName) 已就绪，正在返回主窗口…"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(L10n.text("完成")) {
                viewModel.onBackFromHUD?()
            }
            .lumaProminentButtonStyle()
            .controlSize(.regular)
        }
        .padding(.horizontal, 22)
    }
}

private struct LegacyHUDSurfaceChromeModifier: ViewModifier {
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.85),
                            lineWidth: 1
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.black.opacity(colorScheme == .dark ? 0.35 : 0.10), lineWidth: 0.5)
                )
        }
    }
}

/// Crisp tactile blue upward guide arrow matching Skydive's HUD affordance.
private struct UpwardGuideArrowView: View {
    var body: some View {
        ZStack {
            Image(systemName: "arrowshape.up.fill")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            OnboardingPalette.skyBlue,
                            OnboardingPalette.brandBlue
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: OnboardingPalette.brandBlue.opacity(0.42), radius: 5, y: 2)
        }
    }
}
