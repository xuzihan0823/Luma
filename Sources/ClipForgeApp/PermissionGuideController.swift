import AppKit
import CoreGraphics
import ClipForgeCore

@MainActor
final class PermissionGuideController: NSObject, NSWindowDelegate {
    static let didShowUserDefaultsKey = "ClipForge.didShowScreenRecordingPermissionGuide"

    private var panel: NSPanel?
    private var status = ScreenRecordingPermissionStatus.unchecked
    private var statusMessageOverride: String?
    private var didOpenSettings = false
    private var didRequestPermission = false
    private var activeNotification: NSObjectProtocol?

    private let statusLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let openSettingsButton = NSButton(title: "打开系统设置", target: nil, action: nil)
    private let recheckButton = NSButton(title: "重新检查权限", target: nil, action: nil)
    private let startButton = NSButton(title: "开始使用", target: nil, action: nil)

    override init() {
        super.init()
        activeNotification = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissionState()
            }
        }
    }

    func show() {
        UserDefaults.standard.set(true, forKey: Self.didShowUserDefaultsKey)
        let panel = makePanelIfNeeded()
        refreshPermissionState()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshPermissionState()
    }

    @objc private func openSettings() {
        statusMessageOverride = nil
        if !didRequestPermission {
            didRequestPermission = true
            _ = CGRequestScreenCaptureAccess()
        }

        if CGPreflightScreenCaptureAccess() {
            refreshPermissionState()
            return
        }

        didOpenSettings = true
        guard openSystemSettings() else {
            status = .checkFailed
            statusMessageOverride = "无法自动打开系统设置。请在系统设置的“隐私与安全性”中找到“屏幕录制”，或名称相近的权限页面。"
            updateView()
            return
        }
        refreshPermissionState()
    }

    @objc private func recheckPermission() {
        statusMessageOverride = nil
        refreshPermissionState()
    }

    @objc private func beginUsingApp() {
        panel?.orderOut(nil)
    }

    private func refreshPermissionState() {
        if CGPreflightScreenCaptureAccess() {
            status = .authorized
        } else if didOpenSettings || didRequestPermission {
            status = .needsRestart
        } else {
            status = .denied
        }
        updateView()
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "ClipForge 屏幕录制权限"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.level = .floating

        let root = NSView(frame: panel.contentRect(forFrameRect: panel.frame).insetBy(dx: 24, dy: 20))
        root.autoresizingMask = [.width, .height]

        let card = NSView(frame: root.bounds)
        card.wantsLayer = true
        card.layer?.cornerRadius = 18
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        card.autoresizingMask = [.width, .height]
        root.addSubview(card)

        let title = NSTextField(labelWithString: "允许 ClipForge 读取屏幕内容")
        title.font = NSFont.systemFont(ofSize: 23, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString: "屏幕录制权限用于生成区域、窗口、全屏和长截图。截图会保存在本机，不会自动上传。")
        subtitle.textColor = .secondaryLabelColor
        subtitle.font = NSFont.systemFont(ofSize: 14)

        statusLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        detailLabel.font = NSFont.systemFont(ofSize: 13)
        detailLabel.textColor = .secondaryLabelColor

        let steps = NSTextField(wrappingLabelWithString: "1. 点击“打开系统设置”。\n2. 在“隐私与安全性”中打开“屏幕录制”或名称相近的项目。\n3. 如果列表中没有 ClipForge，请点击“+”并选择当前的 ClipForge.app。\n4. 返回此窗口，点击“重新检查权限”。")
        steps.font = NSFont.systemFont(ofSize: 13)

        openSettingsButton.target = self
        openSettingsButton.action = #selector(openSettings)
        openSettingsButton.bezelStyle = .rounded
        recheckButton.target = self
        recheckButton.action = #selector(recheckPermission)
        recheckButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(beginUsingApp)
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"

        let buttons = NSStackView(views: [openSettingsButton, recheckButton, startButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.distribution = .fillProportionally

        let stack = NSStackView(views: [title, subtitle, statusLabel, detailLabel, steps, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -28),
            subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            steps.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.heightAnchor.constraint(equalToConstant: 32)
        ])

        panel.contentView = root
        self.panel = panel
        return panel
    }

    private func updateView() {
        statusLabel.stringValue = "●  \(status.title)"
        statusLabel.textColor = status.isAuthorized ? .systemGreen : .systemOrange
        detailLabel.stringValue = statusMessageOverride ?? status.message
        openSettingsButton.isHidden = status.isAuthorized
        startButton.isHidden = !status.isAuthorized
        startButton.isEnabled = status.isAuthorized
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
