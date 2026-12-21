import AppKit

@MainActor
final class HotKeySettingsController: NSObject {
    private let manager: GlobalHotKeyManager
    private var panel: NSPanel?
    private var selectors: [GlobalHotKeyCommand: NSPopUpButton] = [:]

    init(manager: GlobalHotKeyManager) {
        self.manager = manager
    }

    func show() {
        let panel = makePanelIfNeeded()
        refreshSelections()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func save() {
        var preferences = HotKeyPreferences.defaults
        for command in [GlobalHotKeyCommand.region, .display, .window, .longCapture] {
            guard let selector = selectors[command],
                  selector.indexOfSelectedItem >= 0,
                  let option = HotKeyOption.allCases[safe: selector.indexOfSelectedItem] else { return }
            preferences.set(option, for: command)
        }

        guard !preferences.hasDuplicates else {
            showError("每个功能必须使用不同的快捷键。")
            return
        }
        guard manager.apply(preferences) else {
            showError("快捷键注册失败，原配置已保留。")
            return
        }
        guard preferences.save() else {
            showError("快捷键已生效，但配置无法保存。")
            return
        }
        panel?.orderOut(nil)
    }

    @objc private func cancel() {
        panel?.orderOut(nil)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 260),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "ClipForge 快捷键"
        panel.isReleasedWhenClosed = false

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 260))
        let stack = NSStackView(frame: root.bounds.insetBy(dx: 24, dy: 20))
        stack.orientation = .vertical
        stack.spacing = 10
        stack.autoresizingMask = [.width, .height]

        let title = NSTextField(labelWithString: "选择后立即生效，重启应用后仍会保留。")
        title.textColor = .secondaryLabelColor
        stack.addArrangedSubview(title)

        addRow(command: .region, title: "区域截图", to: stack)
        addRow(command: .display, title: "全屏截图", to: stack)
        addRow(command: .window, title: "窗口截图", to: stack)
        addRow(command: .longCapture, title: "手动长截图", to: stack)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.addArrangedSubview(NSView())
        buttons.addArrangedSubview(NSButton(title: "取消", target: self, action: #selector(cancel)))
        buttons.addArrangedSubview(NSButton(title: "保存", target: self, action: #selector(save)))
        stack.addArrangedSubview(buttons)
        root.addSubview(stack)
        panel.contentView = root
        self.panel = panel
        return panel
    }

    private func addRow(command: GlobalHotKeyCommand, title: String, to stack: NSStackView) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 12
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 100).isActive = true
        let selector = NSPopUpButton()
        selector.addItems(withTitles: HotKeyOption.allCases.map(\.displayName))
        row.addArrangedSubview(label)
        row.addArrangedSubview(selector)
        stack.addArrangedSubview(row)
        selectors[command] = selector
    }

    private func refreshSelections() {
        let preferences = manager.preferences
        for command in [GlobalHotKeyCommand.region, .display, .window, .longCapture] {
            guard let selector = selectors[command] else { continue }
            selector.selectItem(at: HotKeyOption.allCases.firstIndex(of: preferences.option(for: command)) ?? 0)
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "快捷键设置无效"
        alert.informativeText = message
        alert.runModal()
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
