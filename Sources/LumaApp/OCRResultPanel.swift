import AppKit
import LumaCore

@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let guide = FeatureGuide(.ocr)
    private(set) var panel: NSPanel?
    private(set) var originalText = ""
    private(set) var isRecognizing = false
    private(set) var statusMessage = ""
    private var originalTextView: NSTextView?
    private(set) var layoutPicker: NSSegmentedControl?
    private let layoutItem = NSToolbarItem(itemIdentifier: .init("ocr.layout"))
    private var recognized: OCRTextLayout.Output?
    // Edited text must never be paired with stale screenshot coordinates.
    var currentBounds: [CGRect]? {
        guard let recognized else { return nil }
        if showingSmart { return originalText == recognized.smart ? recognized.smartBounds : nil }
        return originalText == recognized.original ? recognized.originalBounds : nil
    }
    private var originalDraft = ""
    private var smartDraft = ""
    private var showingSmart = true
    private var originalStatusLabel: NSTextField?
    private var ocrProgressIndicator: NSProgressIndicator?
    private var copyOriginalButton: NSButton?
    private let pasteboard: NSPasteboard
    private var onClose: (() -> Void)?

    init(
        pasteboard: NSPasteboard = .general,
        onClose: (() -> Void)? = nil
    ) {
        self.pasteboard = pasteboard
        self.onClose = onClose
        super.init()
    }

    func setOnClose(_ handler: (() -> Void)?) {
        onClose = handler
    }

    func showLoading() {
        let panel = makePanelIfNeeded()
        isRecognizing = true
        resetLayouts()
        statusMessage = L10n.text("正在识别文字…")

        ocrProgressIndicator?.startAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.isEditable = false
        originalTextView?.textColor = .secondaryLabelColor
        originalTextView?.string = ""
        updateActionAvailability()

        present(panel)
    }

    func bringToFront() {
        guard let panel else { return }
        present(panel)
    }

    func show(output: OCRTextLayout.Output) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        resetLayouts(hasResult: true)
        recognized = output
        originalDraft = output.original
        smartDraft = output.smart
        originalText = smartDraft
        statusMessage = L10n.text("可直接编辑")

        ocrProgressIndicator?.stopAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.textColor = .textColor
        originalTextView?.string = originalText
        originalTextView?.isEditable = true
        updateActionAvailability()

        present(panel)
    }

    private func resetLayouts(hasResult: Bool = false) {
        recognized = nil
        originalDraft = ""
        smartDraft = ""
        originalText = ""
        showingSmart = true
        layoutPicker?.selectedSegment = 1
        layoutPicker?.isHidden = !hasResult
        if #available(macOS 15, *) { layoutItem.isHidden = !hasResult }
        originalStatusLabel?.isHidden = hasResult
        originalTextView?.undoManager?.removeAllActions()
    }

    @objc private func switchLayout(_ sender: NSSegmentedControl) {
        let smart = sender.selectedSegment == 1
        guard !isRecognizing, smart != showingSmart, let editor = originalTextView else { return }
        if showingSmart { smartDraft = editor.string } else { originalDraft = editor.string }
        showingSmart = smart
        originalText = smart ? smartDraft : originalDraft
        editor.undoManager?.removeAllActions()
        editor.string = originalText
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
        updateActionAvailability()
    }

    func showRecognitionMessage(_ message: String, isError: Bool) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        resetLayouts()
        statusMessage = message

        ocrProgressIndicator?.stopAnimation(nil)
        originalStatusLabel?.stringValue = message
        originalStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
        originalTextView?.textColor = .textColor
        originalTextView?.string = ""
        originalTextView?.isEditable = true
        updateActionAvailability()

        present(panel)
    }

    func windowDidResize(_ notification: Notification) {
        guard let panel else { return }
        // At narrow widths AppKit otherwise moves both actions into the overflow menu.
        panel.titleVisibility = panel.frame.width < 460 ? .hidden : .visible
    }

    func windowWillClose(_ notification: Notification) {
        guide.dismiss()
        isRecognizing = false
        ocrProgressIndicator?.stopAnimation(nil)
        onClose?()
    }

    func textDidChange(_ notification: Notification) {
        guard !isRecognizing, let textView = originalTextView else { return }
        let updated = textView.string
        guard updated != originalText else { return }
        originalText = updated
        updateActionAvailability()
    }

    @objc private func copyOriginal() {
        let text = currentOriginalText()
        guard text.isEmpty == false else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func setOriginalTextForTesting(_ text: String) {
        let _ = makePanelIfNeeded()
        isRecognizing = false
        originalTextView?.isEditable = true
        originalTextView?.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: originalTextView))
    }

    private func currentOriginalText() -> String {
        if isRecognizing {
            return ""
        }
        return originalTextView?.string ?? originalText
    }

    private func updateActionAvailability() {
        let hasText = originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        copyOriginalButton?.isEnabled = !isRecognizing && hasText
    }

    private func present(_ panel: NSPanel) {
        if !panel.isVisible {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()
        guide.showOnce()
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let rect = CGRect(x: 0, y: 0, width: 520, height: 400)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.text("提取文字")
        panel.delegate = self
        panel.minSize = CGSize(width: 400, height: 280)

        let root = NSView(frame: rect)
        root.autoresizingMask = [.width, .height]
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false

        let statusLabel = NSTextField(wrappingLabelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let picker = NSSegmentedControl(labels: [L10n.text("原始排版"), L10n.text("智能排版")], trackingMode: .selectOne,
                                        target: self, action: #selector(switchLayout(_:)))
        picker.selectedSegment = 1
        picker.isHidden = true
        picker.setAccessibilityLabel(L10n.text("文字排版"))
        picker.setToolTip(L10n.text("按识别框保留原文和行分隔"), forSegment: 0)
        picker.setToolTip(L10n.text("自动处理段落、表格、代码和疑似识别错误"), forSegment: 1)
        layoutPicker = picker

        layoutItem.label = L10n.text("文字排版")
        layoutItem.view = picker
        layoutItem.autovalidates = false

        let (textScroll, textView) = makeScrollableTextView(editable: true)
        guide.attach(.source, to: textScroll)
        textView.delegate = self

        let editor = NSBox()
        editor.boxType = .custom
        editor.titlePosition = .noTitle
        editor.cornerRadius = 16
        editor.borderWidth = 0.5
        editor.borderColor = .separatorColor
        editor.fillColor = NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(white: dark ? 0.04 : 1, alpha: dark ? 0.38 : 0.55)
        }
        editor.contentViewMargins = NSSize(width: 4, height: 5)
        editor.contentView = textScroll

        let copyButton = NSButton(title: L10n.text("复制全文"), target: self, action: #selector(copyOriginal))
        copyButton.controlSize = .large
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyButton.imagePosition = .imageLeading
        copyButton.isEnabled = false
        if #available(macOS 26, *) {
            copyButton.bezelStyle = .glass
            copyButton.bezelColor = .controlAccentColor
            copyButton.tintProminence = .primary
        } else {
            copyButton.bezelStyle = .rounded
        }
        copyButton.keyEquivalent = "\r"
        copyButton.keyEquivalentModifierMask = [.command]
        copyButton.toolTip = L10n.text("复制全文 (⌘↩)")

        guide.attach(.actions, to: copyButton)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [progressIndicator, statusLabel, spacer, copyButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        stack.addArrangedSubview(editor)
        stack.addArrangedSubview(actions)

        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        editor.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        panel.installGlassContent(root)
        panel.titleVisibility = .visible
        let toolbar = NSToolbar(identifier: "OCRToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        panel.toolbarStyle = .unified
        panel.toolbar = toolbar
        let top = (panel.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? root.safeAreaLayoutGuide.topAnchor
        stack.topAnchor.constraint(equalTo: top, constant: 8).isActive = true
        panel.initialFirstResponder = textView

        self.originalTextView = textView
        self.originalStatusLabel = statusLabel
        self.ocrProgressIndicator = progressIndicator
        self.copyOriginalButton = copyButton
        self.panel = panel
        return panel
    }

    private func makeScrollableTextView(editable: Bool) -> (NSScrollView, NSTextView) {
        let scrollView = NSScrollView(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true

        let textView = NSTextView(frame: .zero)
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.textColor = .textColor
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return (scrollView, textView)
    }
}

extension OCRResultPanelController: NSToolbarDelegate {
    private static let helpID = NSToolbarItem.Identifier("ocr.help")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, layoutItem.itemIdentifier, .space, Self.helpID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == layoutItem.itemIdentifier { return layoutItem }
        guard identifier == Self.helpID else { return nil }
        let help = NSToolbarItem(itemIdentifier: identifier)
        help.label = L10n.text("重看使用引导")
        help.toolTip = help.label
        help.image = NSImage(systemSymbolName: "questionmark", accessibilityDescription: help.label)
        help.target = guide
        help.action = #selector(FeatureGuide.replay)
        help.autovalidates = false
        return help
    }
}
