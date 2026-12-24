import AppKit
import ClipForgeCore

@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let guide = FeatureGuide(.ocr)
    private(set) var panel: NSPanel?
    private(set) var originalText = ""
    private(set) var isRecognizing = false
    private(set) var statusMessage = ""
    private var originalTextView: NSTextView?
    private(set) var layoutPicker: NSSegmentedControl?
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
        statusMessage = "正在识别文字…"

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
        resetLayouts()
        originalDraft = output.original
        smartDraft = output.smart
        originalText = smartDraft
        layoutPicker?.isHidden = false
        originalStatusLabel?.isHidden = true
        statusMessage = "可直接编辑"

        ocrProgressIndicator?.stopAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.textColor = .textColor
        originalTextView?.string = originalText
        originalTextView?.isEditable = true
        updateActionAvailability()

        present(panel)
    }

    private func resetLayouts() {
        originalDraft = ""
        smartDraft = ""
        originalText = ""
        showingSmart = true
        layoutPicker?.selectedSegment = 1
        layoutPicker?.isHidden = true
        originalStatusLabel?.isHidden = false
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
        panel.title = "Luma 提取文字"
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
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 0, left: 70, bottom: 0, right: 0)

        let titleLabel = NSTextField(labelWithString: "提取文字")
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false

        let statusLabel = NSTextField(wrappingLabelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.alignment = .right
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let picker = NSSegmentedControl(labels: ["原始排版", "智能排版"], trackingMode: .selectOne,
                                        target: self, action: #selector(switchLayout(_:)))
        picker.selectedSegment = 1
        picker.isHidden = true
        picker.setAccessibilityLabel("文字排版")
        picker.setToolTip("按识别框保留原文和行分隔", forSegment: 0)
        picker.setToolTip("自动处理段落、表格、代码和疑似识别错误", forSegment: 1)
        layoutPicker = picker

        header.addArrangedSubview(titleLabel)
        header.addArrangedSubview(headerSpacer)
        header.addArrangedSubview(progressIndicator)
        header.addArrangedSubview(statusLabel)
        header.addArrangedSubview(picker)
        header.addArrangedSubview(guide.helpButton())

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

        let copyButton = NSButton(title: "复制全文", target: self, action: #selector(copyOriginal))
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
        copyButton.toolTip = "复制全文 (⌘↩)"

        guide.attach(.actions, to: copyButton)

        stack.addArrangedSubview(header)
        stack.addArrangedSubview(editor)
        stack.addArrangedSubview(copyButton)

        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        editor.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        panel.installGlassContent(root)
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
