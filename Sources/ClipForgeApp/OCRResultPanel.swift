import AppKit
import ClipForgeCore

@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let guide = FeatureGuide(.ocr)
    private var panel: NSPanel?
    private(set) var originalText = ""
    private(set) var isRecognizing = false
    private(set) var statusMessage = ""
    private var originalTextView: NSTextView?
    private var originalStatusLabel: NSTextField?
    private var ocrProgressIndicator: NSProgressIndicator?
    private var copyOriginalButton: NSButton?
    private var translateTextButton: NSButton?
    private var onTranslateText: ((String) -> Void)?
    private var onClose: (() -> Void)?

    init(
        onTranslateText: ((String) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.onTranslateText = onTranslateText
        self.onClose = onClose
        super.init()
    }

    func setOnClose(_ handler: (() -> Void)?) {
        onClose = handler
    }

    func setOnTranslateText(_ handler: ((String) -> Void)?) {
        onTranslateText = handler
        updateActionAvailability()
    }

    func showLoading() {
        let panel = makePanelIfNeeded()
        isRecognizing = true
        originalText = ""
        statusMessage = "正在识别文字…"

        ocrProgressIndicator?.startAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.isEditable = false
        originalTextView?.textColor = .secondaryLabelColor
        originalTextView?.string = "正在识别文字…"
        updateActionAvailability()

        present(panel)
    }

    func bringToFront() {
        guard let panel else { return }
        present(panel)
    }

    func show(lines: [OCRLine]) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        originalText = OCRTextLayout.reconstruct(from: lines)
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

    func showRecognitionMessage(_ message: String, isError: Bool) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        originalText = ""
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
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc func sendToTranslation() {
        guard !isRecognizing else { return }
        let text = currentOriginalText()
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return }
        onTranslateText?(text)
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
        let enabled = !isRecognizing && hasText
        copyOriginalButton?.isEnabled = enabled
        translateTextButton?.isHidden = onTranslateText == nil
        translateTextButton?.isEnabled = enabled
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

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 520, height: 380),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Luma 提取文字"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.minSize = CGSize(width: 400, height: 280)

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 520, height: 380))
        let stack = NSStackView(frame: root.bounds.insetBy(dx: 20, dy: 20))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.autoresizingMask = [.width, .height]

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let titleLabel = NSTextField(labelWithString: "识别结果")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        header.addArrangedSubview(titleLabel)
        header.addArrangedSubview(progressIndicator)
        header.addArrangedSubview(statusLabel)
        header.addArrangedSubview(headerSpacer)
        header.addArrangedSubview(guide.helpButton())

        let (textScroll, textView) = makeScrollableTextView(editable: true)
        guide.attach(.source, to: textScroll)
        textView.delegate = self

        let translateButton = NSButton(title: "翻译此文本…", target: self, action: #selector(sendToTranslation))
        translateButton.bezelStyle = .rounded
        translateButton.isHidden = onTranslateText == nil
        translateButton.isEnabled = false

        let copyButton = NSButton(title: "复制全文", target: self, action: #selector(copyOriginal))
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        copyButton.keyEquivalentModifierMask = [.command]
        copyButton.isEnabled = false

        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonStack = NSStackView(views: [
            translateButton,
            bottomSpacer,
            copyButton
        ])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8
        guide.attach(.actions, to: buttonStack)

        stack.addArrangedSubview(header)
        stack.addArrangedSubview(textScroll)
        stack.addArrangedSubview(buttonStack)

        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        textScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        buttonStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        root.addSubview(stack)
        panel.contentView = root

        self.originalTextView = textView
        self.originalStatusLabel = statusLabel
        self.ocrProgressIndicator = progressIndicator
        self.copyOriginalButton = copyButton
        self.translateTextButton = translateButton
        self.panel = panel
        return panel
    }

    private func makeScrollableTextView(editable: Bool) -> (NSScrollView, NSTextView) {
        let scrollView = NSScrollView(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.autohidesScrollers = true

        let textView = NSTextView(frame: .zero)
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.textColor = .textColor
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return (scrollView, textView)
    }
}
