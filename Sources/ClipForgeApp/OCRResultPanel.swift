import AppKit
import ClipForgeCore

@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private var panel: NSPanel?
    private(set) var originalText = ""
    private(set) var translatedText = ""
    private(set) var isRecognizing = false
    private(set) var statusMessage = ""
    private var originalTextView: NSTextView?
    private var translationTextView: NSTextView?
    private var originalStatusLabel: NSTextField?
    private var ocrProgressIndicator: NSProgressIndicator?
    private var providerLabel: NSTextField?
    private var targetLanguagePopup: NSPopUpButton?
    private var copyOriginalButton: NSButton?
    private var copyTranslationButton: NSButton?
    private var translateButton: NSButton?
    private let translationService: (any TranslationService)?
    private let translationDefaults: UserDefaults
    private let onOpenSettings: (() -> Void)?
    private var onClose: (() -> Void)?
    private(set) var translationTask: Task<Void, Never>?
    private var translationSequence = TranslationRequestSequence()

    init(
        translationService: (any TranslationService)? = nil,
        translationDefaults: UserDefaults = .standard,
        onOpenSettings: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.translationService = translationService
        self.translationDefaults = translationDefaults
        self.onOpenSettings = onOpenSettings
        self.onClose = onClose
        super.init()
    }

    func setOnClose(_ handler: (() -> Void)?) {
        onClose = handler
    }

    func showLoading() {
        let panel = makePanelIfNeeded()
        isRecognizing = true
        originalText = ""
        statusMessage = "正在识别文字…"
        refreshTranslationSettings(resetTargetLanguage: true)

        ocrProgressIndicator?.startAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.isEditable = false
        originalTextView?.textColor = .secondaryLabelColor
        originalTextView?.string = "正在识别文字…"
        translationTextView?.string = "等待文字识别完成…"
        copyOriginalButton?.isEnabled = false
        copyTranslationButton?.isEnabled = false
        translateButton?.isEnabled = false

        present(panel)
    }

    func bringToFront() {
        guard let panel else { return }
        present(panel)
    }

    func show(lines: [OCRLine]) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        originalText = lines.map(\.text).joined(separator: "\n")
        statusMessage = "可直接编辑原文"
        refreshTranslationSettings(resetTargetLanguage: true)

        ocrProgressIndicator?.stopAnimation(nil)
        originalStatusLabel?.stringValue = statusMessage
        originalStatusLabel?.textColor = .secondaryLabelColor
        originalTextView?.textColor = .textColor
        originalTextView?.string = originalText
        originalTextView?.isEditable = true
        updateSourceActionAvailability()

        present(panel)
    }

    func showRecognitionMessage(_ message: String, isError: Bool) {
        let panel = makePanelIfNeeded()
        isRecognizing = false
        originalText = ""
        statusMessage = message
        refreshTranslationSettings(resetTargetLanguage: true)

        ocrProgressIndicator?.stopAnimation(nil)
        originalStatusLabel?.stringValue = message
        originalStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
        originalTextView?.textColor = .textColor
        originalTextView?.string = ""
        originalTextView?.isEditable = true
        translationTextView?.string = message
        updateSourceActionAvailability()

        present(panel)
    }

    func windowWillClose(_ notification: Notification) {
        isRecognizing = false
        ocrProgressIndicator?.stopAnimation(nil)
        invalidateTranslation()
        onClose?()
    }

    func textDidChange(_ notification: Notification) {
        guard !isRecognizing, let textView = originalTextView else { return }
        let updated = textView.string
        guard updated != originalText else { return }
        originalText = updated
        updateSourceActionAvailability()
        invalidateTranslation()
    }

    @objc func invalidateTranslation() {
        translationTask?.cancel()
        translationTask = nil
        _ = translationSequence.begin()
        translatedText = ""
        if isRecognizing {
            translationTextView?.string = "等待文字识别完成…"
        } else {
            translationTextView?.string = "点击“翻译”获取结果。"
        }
        copyTranslationButton?.isEnabled = false
    }

    func refreshTranslationSettings(resetTargetLanguage: Bool = false) {
        invalidateTranslation()
        let settings = TranslationSettings.load(from: translationDefaults)
        providerLabel?.stringValue = "当前翻译服务：\(settings.provider.displayName)"
        if resetTargetLanguage, let popup = targetLanguagePopup {
            let languages = TranslationLanguage.targetLanguages
            if let index = languages.firstIndex(of: settings.targetLanguage) {
                popup.selectItem(at: index)
            }
        }
    }

    @objc private func copyOriginal() {
        let text = currentOriginalText()
        guard text.isEmpty == false else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc private func copyTranslation() {
        guard translatedText.isEmpty == false else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(translatedText, forType: .string)
    }

    @objc private func openTranslationSettings() {
        onOpenSettings?()
    }

    @objc func translateText() {
        guard !isRecognizing else { return }
        let sourceText = currentOriginalText()
        originalText = sourceText
        let settings = TranslationSettings.load(from: translationDefaults)
        providerLabel?.stringValue = "当前翻译服务：\(settings.provider.displayName)"
        let targetLanguage = selectedTargetLanguage() ?? settings.targetLanguage
        let request = TranslationRequest(
            sourceText: sourceText,
            sourceLanguage: settings.sourceLanguage.requestIdentifier,
            targetLanguage: targetLanguage.rawValue
        )
        let requestID = translationSequence.begin()
        translationTask?.cancel()
        translatedText = ""
        copyTranslationButton?.isEnabled = false
        translationTextView?.string = "翻译中…"
        let service = translationService ?? ConfiguredTranslationService(
            overrideConfiguration: .init(settings: settings, apiKey: nil)
        )
        translationTask = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await service.translate(request)
                try Task.checkCancellation()
                guard let self, self.translationSequence.isCurrent(requestID) else { return }
                self.translatedText = result.translatedText
                self.translationTextView?.string = result.translatedText
                self.copyTranslationButton?.isEnabled = result.translatedText.isEmpty == false
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.translationSequence.isCurrent(requestID) else { return }
                self.translatedText = ""
                self.copyTranslationButton?.isEnabled = false
                self.translationTextView?.string = "翻译失败：\(error.localizedDescription)"
            }
        }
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

    private func updateSourceActionAvailability() {
        let hasText = originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        copyOriginalButton?.isEnabled = !isRecognizing && hasText
        translateButton?.isEnabled = !isRecognizing && hasText
    }

    private func present(_ panel: NSPanel) {
        if !panel.isVisible {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    private func selectedTargetLanguage() -> TranslationLanguage? {
        guard let popup = targetLanguagePopup else { return nil }
        let languages = TranslationLanguage.targetLanguages
        let index = popup.indexOfSelectedItem
        guard languages.indices.contains(index) else { return nil }
        return languages[index]
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 580, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Luma OCR"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.minSize = CGSize(width: 460, height: 380)

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 580, height: 540))
        let stack = NSStackView(frame: root.bounds.insetBy(dx: 20, dy: 20))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.autoresizingMask = [.width, .height]

        let originalHeader = NSStackView()
        originalHeader.orientation = .horizontal
        originalHeader.alignment = .centerY
        originalHeader.spacing = 8

        let originalLabel = NSTextField(labelWithString: "原文")
        originalLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false

        let originalStatusLabel = NSTextField(labelWithString: "")
        originalStatusLabel.font = NSFont.systemFont(ofSize: 12)
        originalStatusLabel.textColor = .secondaryLabelColor
        originalStatusLabel.lineBreakMode = .byTruncatingTail

        let originalHeaderSpacer = NSView()
        originalHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        originalHeader.addArrangedSubview(originalLabel)
        originalHeader.addArrangedSubview(progressIndicator)
        originalHeader.addArrangedSubview(originalStatusLabel)
        originalHeader.addArrangedSubview(originalHeaderSpacer)

        let (originalScroll, originalTextView) = makeScrollableTextView(editable: true)
        originalTextView.delegate = self

        let translationHeader = NSStackView()
        translationHeader.orientation = .horizontal
        translationHeader.alignment = .centerY
        translationHeader.spacing = 8

        let translationLabel = NSTextField(labelWithString: "译文")
        translationLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        let providerLabel = NSTextField(labelWithString: "")
        providerLabel.font = NSFont.systemFont(ofSize: 12)
        providerLabel.textColor = .secondaryLabelColor

        let settingsButton = NSButton(title: "翻译设置…", target: self, action: #selector(openTranslationSettings))
        settingsButton.controlSize = .small
        settingsButton.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        translationHeader.addArrangedSubview(translationLabel)
        translationHeader.addArrangedSubview(providerLabel)
        translationHeader.addArrangedSubview(spacer)
        translationHeader.addArrangedSubview(settingsButton)

        let (translationScroll, translationTextView) = makeScrollableTextView(editable: false)

        let targetLabel = NSTextField(labelWithString: "目标语言")
        targetLabel.font = NSFont.systemFont(ofSize: 12)
        targetLabel.textColor = .secondaryLabelColor

        let targetPopup = NSPopUpButton()
        targetPopup.addItems(withTitles: TranslationLanguage.targetLanguages.map(\.displayName))
        targetPopup.target = self
        targetPopup.action = #selector(invalidateTranslation)

        let copyButton = NSButton(title: "复制原文", target: self, action: #selector(copyOriginal))
        let copyTranslationButton = NSButton(title: "复制译文", target: self, action: #selector(copyTranslation))
        copyTranslationButton.isEnabled = false
        let translateButton = NSButton(title: "翻译", target: self, action: #selector(translateText))
        translateButton.bezelStyle = .rounded
        translateButton.keyEquivalent = "\r"
        translateButton.keyEquivalentModifierMask = [.command]
        translateButton.toolTip = "翻译 (⌘↩)"

        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonStack = NSStackView(views: [
            targetLabel,
            targetPopup,
            bottomSpacer,
            copyButton,
            copyTranslationButton,
            translateButton
        ])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8

        stack.addArrangedSubview(originalHeader)
        stack.addArrangedSubview(originalScroll)
        stack.addArrangedSubview(translationHeader)
        stack.addArrangedSubview(translationScroll)
        stack.addArrangedSubview(buttonStack)

        originalHeader.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        originalScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        translationScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        translationHeader.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        buttonStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        originalScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        translationScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        originalScroll.heightAnchor.constraint(equalTo: translationScroll.heightAnchor).isActive = true

        root.addSubview(stack)
        panel.contentView = root

        self.originalTextView = originalTextView
        self.translationTextView = translationTextView
        self.originalStatusLabel = originalStatusLabel
        self.ocrProgressIndicator = progressIndicator
        self.providerLabel = providerLabel
        self.targetLanguagePopup = targetPopup
        self.copyOriginalButton = copyButton
        self.copyTranslationButton = copyTranslationButton
        self.translateButton = translateButton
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
