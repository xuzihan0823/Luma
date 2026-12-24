import AppKit
import ClipForgeCore

@MainActor
final class TranslationResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let guide = FeatureGuide(.translation)
    private var panel: NSPanel?
    private(set) var sourceText = ""
    private(set) var translatedText = ""
    private(set) var isPreparingSource = false
    private(set) var statusMessage = ""
    private var sourceTextView: NSTextView?
    private var translationTextView: NSTextView?
    private var sourceStatusLabel: NSTextField?
    private var progressIndicator: NSProgressIndicator?
    private var providerLabel: NSTextField?
    private var targetLanguagePopup: NSPopUpButton?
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
        isPreparingSource = true
        sourceText = ""
        statusMessage = "正在提取截图文字…"
        refreshTranslationSettings(resetTargetLanguage: true)

        progressIndicator?.startAnimation(nil)
        sourceStatusLabel?.stringValue = statusMessage
        sourceStatusLabel?.textColor = .secondaryLabelColor
        sourceTextView?.isEditable = false
        sourceTextView?.textColor = .secondaryLabelColor
        sourceTextView?.string = "正在提取截图文字…"
        translationTextView?.string = "等待提取文字后开始翻译…"
        copyTranslationButton?.isEnabled = false
        translateButton?.isEnabled = false

        present(panel)
    }

    func bringToFront() {
        guard let panel else { return }
        present(panel)
    }

    func showPreparedSource(_ text: String, autoTranslate: Bool = true) {
        let panel = makePanelIfNeeded()
        isPreparingSource = false
        sourceText = text
        statusMessage = "可直接编辑原文"
        refreshTranslationSettings(resetTargetLanguage: true)

        progressIndicator?.stopAnimation(nil)
        sourceStatusLabel?.stringValue = statusMessage
        sourceStatusLabel?.textColor = .secondaryLabelColor
        sourceTextView?.textColor = .textColor
        sourceTextView?.string = sourceText
        sourceTextView?.isEditable = true
        updateSourceActionAvailability()

        present(panel)

        if autoTranslate, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            translateText()
        }
    }

    func showPreparationMessage(_ message: String, isError: Bool) {
        let panel = makePanelIfNeeded()
        isPreparingSource = false
        sourceText = ""
        statusMessage = message
        refreshTranslationSettings(resetTargetLanguage: true)

        progressIndicator?.stopAnimation(nil)
        sourceStatusLabel?.stringValue = message
        sourceStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
        sourceTextView?.textColor = .textColor
        sourceTextView?.string = ""
        sourceTextView?.isEditable = true
        translationTextView?.string = message
        updateSourceActionAvailability()

        present(panel)
    }

    func windowWillClose(_ notification: Notification) {
        guide.dismiss()
        isPreparingSource = false
        progressIndicator?.stopAnimation(nil)
        invalidateTranslation()
        onClose?()
    }

    func textDidChange(_ notification: Notification) {
        guard !isPreparingSource, let textView = sourceTextView else { return }
        let updated = textView.string
        guard updated != sourceText else { return }
        sourceText = updated
        updateSourceActionAvailability()
        invalidateTranslation()
    }

    @objc func invalidateTranslation() {
        translationTask?.cancel()
        translationTask = nil
        _ = translationSequence.begin()
        translatedText = ""
        if isPreparingSource {
            translationTextView?.string = "等待提取文字后开始翻译…"
        } else {
            translationTextView?.string = "点击“翻译”获取结果。"
        }
        copyTranslationButton?.isEnabled = false
    }

    func refreshTranslationSettings(resetTargetLanguage: Bool = false) {
        invalidateTranslation()
        let settings = TranslationSettings.load(from: translationDefaults)
        updateProviderLabel(settings)
        if resetTargetLanguage, let popup = targetLanguagePopup {
            let languages = TranslationLanguage.targetLanguages
            if let index = languages.firstIndex(of: settings.targetLanguage) {
                popup.selectItem(at: index)
            }
        }
    }

    private func updateProviderLabel(_ settings: TranslationSettings) {
        let name = settings.provider == .openAICompatible
            ? "\(settings.provider.shortName) · \(settings.openAIModel)"
            : settings.provider.displayName
        providerLabel?.stringValue = "当前翻译服务：\(name)"
        providerLabel?.toolTip = name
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
        guard !isPreparingSource else { return }
        let currentText = currentSourceText()
        sourceText = currentText
        let settings = TranslationSettings.load(from: translationDefaults)
        updateProviderLabel(settings)
        let targetLanguage = selectedTargetLanguage() ?? settings.targetLanguage
        let request = TranslationRequest(
            sourceText: currentText,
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

    func setSourceTextForTesting(_ text: String) {
        let _ = makePanelIfNeeded()
        isPreparingSource = false
        sourceTextView?.isEditable = true
        sourceTextView?.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: sourceTextView))
    }

    private func currentSourceText() -> String {
        if isPreparingSource {
            return ""
        }
        return sourceTextView?.string ?? sourceText
    }

    private func updateSourceActionAvailability() {
        let hasText = sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        translateButton?.isEnabled = !isPreparingSource && hasText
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
        panel.title = "Luma 翻译"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.minSize = CGSize(width: 460, height: 380)

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 580, height: 540))
        let stack = NSStackView(frame: root.bounds.insetBy(dx: 20, dy: 20))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.autoresizingMask = [.width, .height]

        let sourceHeader = NSStackView()
        sourceHeader.orientation = .horizontal
        sourceHeader.alignment = .centerY
        sourceHeader.spacing = 8

        let sourceLabel = NSTextField(labelWithString: "原文")
        sourceLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false

        let sourceStatusLabel = NSTextField(labelWithString: "")
        sourceStatusLabel.font = NSFont.systemFont(ofSize: 12)
        sourceStatusLabel.textColor = .secondaryLabelColor
        sourceStatusLabel.lineBreakMode = .byTruncatingTail

        let sourceHeaderSpacer = NSView()
        sourceHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        sourceHeader.addArrangedSubview(sourceLabel)
        sourceHeader.addArrangedSubview(progressIndicator)
        sourceHeader.addArrangedSubview(sourceStatusLabel)
        sourceHeader.addArrangedSubview(sourceHeaderSpacer)
        sourceHeader.addArrangedSubview(guide.helpButton())

        let (sourceScroll, sourceTextView) = makeScrollableTextView(editable: true)
        sourceTextView.delegate = self

        let translationHeader = NSStackView()
        translationHeader.orientation = .horizontal
        translationHeader.alignment = .centerY
        translationHeader.spacing = 8

        let translationLabel = NSTextField(labelWithString: "译文")
        translationLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        let providerLabel = NSTextField(labelWithString: "")
        providerLabel.font = NSFont.systemFont(ofSize: 12)
        providerLabel.textColor = .secondaryLabelColor
        providerLabel.lineBreakMode = .byTruncatingMiddle
        providerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let settingsButton = NSButton(title: "翻译设置…", target: self, action: #selector(openTranslationSettings))
        settingsButton.controlSize = .small
        settingsButton.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        translationHeader.addArrangedSubview(translationLabel)
        translationHeader.addArrangedSubview(providerLabel)
        translationHeader.addArrangedSubview(spacer)
        translationHeader.addArrangedSubview(settingsButton)
        guide.attach(.provider, to: translationHeader)
        guide.attach(.source, to: sourceScroll)

        let (translationScroll, translationTextView) = makeScrollableTextView(editable: false)

        let targetLabel = NSTextField(labelWithString: "目标语言")
        targetLabel.font = NSFont.systemFont(ofSize: 12)
        targetLabel.textColor = .secondaryLabelColor

        let targetPopup = NSPopUpButton()
        targetPopup.addItems(withTitles: TranslationLanguage.targetLanguages.map(\.displayName))
        targetPopup.target = self
        targetPopup.action = #selector(invalidateTranslation)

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
            copyTranslationButton,
            translateButton
        ])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8
        guide.attach(.actions, to: buttonStack)

        stack.addArrangedSubview(sourceHeader)
        stack.addArrangedSubview(sourceScroll)
        stack.addArrangedSubview(translationHeader)
        stack.addArrangedSubview(translationScroll)
        stack.addArrangedSubview(buttonStack)

        sourceHeader.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sourceScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        translationScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        translationHeader.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        buttonStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sourceScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        translationScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        translationScroll.heightAnchor.constraint(equalTo: sourceScroll.heightAnchor, multiplier: 1.35).isActive = true

        root.addSubview(stack)
        panel.contentView = root

        self.sourceTextView = sourceTextView
        self.translationTextView = translationTextView
        self.sourceStatusLabel = sourceStatusLabel
        self.progressIndicator = progressIndicator
        self.providerLabel = providerLabel
        self.targetLanguagePopup = targetPopup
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
