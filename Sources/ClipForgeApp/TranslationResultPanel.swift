import AppKit
import ClipForgeCore

@MainActor
final class TranslationResultPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let guide = FeatureGuide(.translation)
    private(set) var panel: NSPanel?
    private(set) var sourceText = ""
    private(set) var translatedText = ""
    private(set) var isPreparingSource = false
    private(set) var statusMessage = ""
    private(set) var imageSource: TranslationImageSource?
    private(set) var pairs: [TranslationBatch.Pair] = []
    private(set) var translationTask: Task<Void, Never>?
    private var translationSequence = TranslationRequestSequence()
    private var preparationSettings: TranslationSettings?
    private let translationService: (any TranslationService)?
    private let translationDefaults: UserDefaults
    private let onOpenSettings: (() -> Void)?
    private var onClose: (() -> Void)?

    private let sourceTextView = NSTextView()
    private let resultView = NSTextView()
    private let bilingualView = NSTextView()
    private let editors = NSStackView()
    private let bilingualScroll = NSScrollView()
    private let overlay = TranslationOverlay()
    private let statusLabel = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let providerLabel = NSTextField(labelWithString: "")
    let modelPopup = NSPopUpButton()
    private let targetPopup = NSPopUpButton()
    private let copyButton = NSButton()
    private let translateButton = NSButton()
    private lazy var modes = NSSegmentedControl(labels: ["翻译", "双语对照", "原图覆盖"],
                                                trackingMode: .selectOne, target: self, action: #selector(switchMode))
    private var labels: [TranslationImageSource.Label]?
    var displayedTranslation: String { resultView.string }
    var canShowOverlay: Bool { labels != nil }
    var canCopy: Bool { copyButton.isEnabled }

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

    func setOnClose(_ handler: (() -> Void)?) { onClose = handler }

    func showLoading() {
        let panel = makePanelIfNeeded()
        imageSource = nil
        isPreparingSource = true
        sourceText = ""
        sourceTextView.string = ""
        sourceTextView.isEditable = false
        sourceTextView.undoManager?.removeAllActions()
        refreshTranslationSettings(resetTargetLanguage: true)
        preparationSettings = TranslationSettings.load(from: translationDefaults)
        progress.startAnimation(nil)
        setStatus("正在提取截图文字…")
        present(panel)
    }

    func bringToFront() {
        if let panel { present(panel) }
    }

    func showPreparedSource(_ text: String, autoTranslate: Bool = true, image: TranslationImageSource? = nil) {
        let panel = makePanelIfNeeded()
        // Saving a different destination while Vision is running requires another explicit click.
        let changed = isPreparingSource && preparationSettings != TranslationSettings.load(from: translationDefaults)
        isPreparingSource = false
        imageSource = image
        sourceText = text
        sourceTextView.undoManager?.removeAllActions()
        sourceTextView.string = text
        sourceTextView.isEditable = true
        sourceTextView.setSelectedRange(NSRange(location: 0, length: 0))
        sourceTextView.scrollRangeToVisible(sourceTextView.selectedRange())
        refreshTranslationSettings(resetTargetLanguage: true)
        present(panel)
        if changed {
            setStatus("翻译设置已更改，请确认服务后点「翻译」。")
        } else if autoTranslate && translateButton.isEnabled {
            translateText()
        }
    }

    func showPreparationMessage(_ message: String, isError: Bool) {
        showPreparedSource("", autoTranslate: false)
        setStatus(message, error: isError)
        resultView.string = message
    }

    func windowWillClose(_ notification: Notification) {
        guide.dismiss()
        isPreparingSource = false
        imageSource = nil
        invalidateTranslation()
        onClose?()
    }

    func textDidChange(_ notification: Notification) {
        guard !isPreparingSource, sourceTextView.string != sourceText else { return }
        sourceText = sourceTextView.string
        let hadImage = imageSource != nil
        imageSource = nil
        invalidateTranslation()
        if hadImage { setStatus("原文已编辑，本次仅提供文本和双语对照。") }
    }

    @objc func invalidateTranslation() {
        translationTask?.cancel()
        translationTask = nil
        _ = translationSequence.begin()
        progress.stopAnimation(nil)
        translatedText = ""
        pairs = []
        labels = nil
        overlay.clear()
        modes.selectedSegment = 0
        modes.setEnabled(false, forSegment: 1)
        modes.setEnabled(false, forSegment: 2)
        switchMode()
        bilingualView.string = ""
        resultView.string = isPreparingSource ? "等待提取文字后开始翻译…" : "点击「翻译」获取结果。"
        copyButton.isEnabled = false
        translateButton.title = "翻译"
        translateButton.isEnabled = !isPreparingSource && !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        targetPopup.isEnabled = !isPreparingSource
        modelPopup.isEnabled = !isPreparingSource
        setStatus(isPreparingSource ? "正在提取截图文字…" : "可编辑原文后重新翻译")
    }

    func refreshTranslationSettings(resetTargetLanguage: Bool = false) {
        preparationSettings = nil
        invalidateTranslation()
        let settings = TranslationSettings.load(from: translationDefaults)
        providerLabel.stringValue = settings.provider.shortName
        modelPopup.removeAllItems()
        modelPopup.isHidden = settings.provider != .openAICompatible
        if settings.provider == .openAICompatible {
            let key = try? OpenAICompatibleTranslationService.modelListKey(for: settings.openAIBaseURL)
            let models = key.flatMap { settings.modelLists?[$0]?.ids } ?? []
            modelPopup.addItems(withTitles: models)
            if !models.contains(settings.openAIModel) { modelPopup.addItem(withTitle: settings.openAIModel) }
            modelPopup.selectItem(withTitle: settings.openAIModel)
        }
        if resetTargetLanguage, let index = TranslationLanguage.targetLanguages.firstIndex(of: settings.targetLanguage) {
            targetPopup.selectItem(at: index)
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        statusMessage = text
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    @objc private func copyTranslation() {
        guard canCopy, !translatedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(translatedText, forType: .string)
    }

    @objc private func openTranslationSettings() { onOpenSettings?() }

    @objc private func switchMode() {
        let index = modes.selectedSegment
        editors.isHidden = index != 0
        bilingualScroll.isHidden = index != 1
        overlay.isHidden = index != 2
        if index == 2, let imageSource, let labels {
            overlay.show(imageSource, labels: labels)
            setStatus("双指缩放查看覆盖效果，完整译文见双语对照。")
        } else if !translatedText.isEmpty {
            setStatus(completionStatus)
        }
    }

    private var completionStatus: String {
        if imageSource != nil && !canShowOverlay { return "译文与原图行数不匹配，请查看双语对照。" }
        return "翻译完成 · 原文 \(sourceText.count) 字"
    }

    @objc private func toggleTranslation() {
        if translationTask != nil {
            invalidateTranslation()
            setStatus("已停止翻译")
        } else {
            translateText()
        }
    }

    func currentTranslationSettings() -> TranslationSettings {
        var settings = TranslationSettings.load(from: translationDefaults)
        if settings.provider == .openAICompatible, let model = modelPopup.titleOfSelectedItem {
            settings.openAIModel = model
        }
        let languages = TranslationLanguage.targetLanguages
        if languages.indices.contains(targetPopup.indexOfSelectedItem) {
            settings.targetLanguage = languages[targetPopup.indexOfSelectedItem]
        }
        return settings
    }

    @objc func translateText() {
        guard !isPreparingSource else { return }
        let input = sourceText
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        invalidateTranslation()
        let settings = currentTranslationSettings()
        let sourceLanguage = settings.sourceLanguage.requestIdentifier
        let service = translationService ?? ConfiguredTranslationService(
            overrideConfiguration: .init(settings: settings, apiKey: nil)
        )
        let id = translationSequence.begin()
        resultView.string = ""
        progress.startAnimation(nil)
        translateButton.title = "停止"
        setStatus("正在分段…")
        translationTask = Task { [weak self] in
            let batches = await Self.prepareBatches(input)
            var completed = ""
            var position = 0
            do {
                for (i, batch) in batches.enumerated() {
                    try Task.checkCancellation()
                    guard let self, self.translationSequence.isCurrent(id) else { return }
                    position = i + 1
                    self.setStatus("正在翻译 · \(position) / \(batches.count)")
                    let request = TranslationRequest(sourceText: batch.text, sourceLanguage: sourceLanguage,
                                                     targetLanguage: settings.targetLanguage.rawValue)
                    let offset = self.resultView.textStorage?.length ?? 0
                    self.appendOutput(batch.separator)
                    let result = try await service.translate(request) { [weak self] delta in
                        await self?.receive(delta, id: id)
                    }
                    try Task.checkCancellation()
                    guard self.translationSequence.isCurrent(id) else { return }
                    let text = result.translatedText
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw TranslationError.failed("服务返回了空译文。")
                    }
                    completed += batch.separator + text
                    // Replace only this batch's live preview, including trimmed edges.
                    if let storage = self.resultView.textStorage {
                        storage.deleteCharacters(in: NSRange(location: offset, length: storage.length - offset))
                    }
                    self.appendOutput(batch.separator + text)
                    self.addPairs(batch.pairs(for: text))
                }
                guard let self, self.translationSequence.isCurrent(id), !Task.isCancelled else { return }
                self.translatedText = completed
                self.labels = self.imageSource?.labels(for: self.pairs)
                self.modes.setEnabled(self.canShowOverlay, forSegment: 2)
                self.copyButton.isEnabled = !completed.isEmpty
                self.setStatus(self.completionStatus)
            } catch {
                guard let self, self.translationSequence.isCurrent(id), !Task.isCancelled else { return }
                self.modes.selectedSegment = 0
                self.switchMode()
                self.setStatus("第 \(position) 段失败 · 译文不完整", error: true)
                self.appendOutput("\n翻译失败：\(error.localizedDescription)")
            }
            guard let self, self.translationSequence.isCurrent(id) else { return }
            self.progress.stopAnimation(nil)
            self.translateButton.title = "翻译"
            self.translationTask = nil
        }
    }

    private nonisolated static func prepareBatches(_ input: String) async -> [TranslationBatch] {
        TranslationBatch.split(input)
    }

    private func receive(_ delta: String, id: Int) {
        guard !Task.isCancelled, translationSequence.isCurrent(id) else { return }
        appendOutput(delta)
    }

    private func appendOutput(_ text: String) {
        guard !text.isEmpty else { return }
        let follow = resultView.visibleRect.maxY >= resultView.bounds.maxY - 12
        resultView.textStorage?.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor
        ]))
        if follow { resultView.scrollToEndOfDocument(nil) }
    }

    private func addPairs(_ rows: [TranslationBatch.Pair]) {
        for row in rows {
            bilingualView.textStorage?.append(NSAttributedString(string: (pairs.isEmpty ? "" : "\n\n") + row.source + "\n",
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
            bilingualView.textStorage?.append(NSAttributedString(string: row.translation,
                attributes: [.font: NSFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: NSColor.labelColor]))
            pairs.append(row)
        }
        modes.setEnabled(!pairs.isEmpty, forSegment: 1)
    }

    func setSourceTextForTesting(_ text: String) {
        _ = makePanelIfNeeded()
        isPreparingSource = false
        sourceTextView.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: sourceTextView))
    }

    private func present(_ panel: NSPanel) {
        if !panel.isVisible { panel.center() }
        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()
        guide.showOnce()
        NSApp?.activate(ignoringOtherApps: true)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }
        let frame = NSRect(x: 0, y: 0, width: 710, height: 570)
        let window = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        window.title = "Luma 翻译"
        window.delegate = self
        window.minSize = CGSize(width: 560, height: 420)
        let root = NSView(frame: frame)
        root.autoresizingMask = [.width, .height]
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        func spacer() -> NSView {
            let view = NSView()
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return view
        }
        func row(_ views: [NSView]) -> NSStackView {
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            return row
        }
        modes.selectedSegment = 0
        modes.setAccessibilityLabel("翻译视图")
        modes.setToolTip("截图翻译完成且原文可定位时可用", forSegment: 2)
        let title = NSTextField(labelWithString: "翻译")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        let header = row([title, spacer(), modes, spacer(), guide.helpButton()])
        header.edgeInsets = NSEdgeInsets(top: 0, left: 70, bottom: 0, right: 0)

        providerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        modelPopup.target = self
        modelPopup.action = #selector(invalidateTranslation)
        modelPopup.setAccessibilityLabel("本次翻译模型")
        modelPopup.toolTip = "切换本次翻译模型，不改变设置中的默认模型"
        modelPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modelPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 250).isActive = true
        targetPopup.addItems(withTitles: TranslationLanguage.targetLanguages.map(\.displayName))
        targetPopup.target = self
        targetPopup.action = #selector(invalidateTranslation)
        targetPopup.setAccessibilityLabel("目标语言")
        let settings = NSButton(title: "翻译设置…", target: self, action: #selector(openTranslationSettings))
        settings.controlSize = .small
        let service = row([providerLabel, modelPopup, spacer(), NSTextField(labelWithString: "译为"), targetPopup, settings])
        guide.attach(.provider, to: service)

        let body = NSView(frame: NSRect(x: 0, y: 0, width: 660, height: 400))
        editors.orientation = .vertical
        editors.alignment = .leading
        editors.spacing = 6
        let source = NSScrollView()
        let result = NSScrollView()
        configure(source, sourceTextView, editable: true)
        configure(result, resultView)
        configure(bilingualScroll, bilingualView)
        sourceTextView.delegate = self
        sourceTextView.setAccessibilityLabel("可编辑原文")
        resultView.setAccessibilityLabel("译文")
        bilingualView.setAccessibilityLabel("原文与译文对照")
        guide.attach(.source, to: source)
        for (name, scroll) in [("原文", source), ("译文", result)] {
            let label = NSTextField(labelWithString: name)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .secondaryLabelColor
            editors.addArrangedSubview(label)
            editors.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: editors.widthAnchor).isActive = true
        }
        result.heightAnchor.constraint(equalTo: source.heightAnchor, multiplier: 1.25).isActive = true
        for view in [editors, bilingualScroll, overlay] as [NSView] {
            view.frame = body.bounds
            view.autoresizingMask = [.width, .height]
            body.addSubview(view)
        }
        overlay.onFailure = { [weak self] in
            self?.modes.selectedSegment = 1
            self?.switchMode()
            self?.setStatus("无法打开截图，请查看双语对照。", error: true)
        }
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyButton.title = "复制译文"
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyButton.imagePosition = .imageLeading
        copyButton.target = self
        copyButton.action = #selector(copyTranslation)
        translateButton.title = "翻译"
        translateButton.target = self
        translateButton.action = #selector(toggleTranslation)
        translateButton.keyEquivalent = "\r"
        translateButton.keyEquivalentModifierMask = [.command]
        translateButton.toolTip = "翻译或停止 (⌘↩)"
        if #available(macOS 26, *) {
            copyButton.bezelStyle = .glass
            translateButton.bezelStyle = .glass
            translateButton.bezelColor = .controlAccentColor
            translateButton.tintProminence = .primary
        }
        let actions = row([progress, statusLabel, spacer(), copyButton, translateButton])
        guide.attach(.actions, to: actions)
        for view in [header, service, body, actions] as [NSView] {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        body.heightAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        window.installGlassContent(root)
        window.initialFirstResponder = sourceTextView
        self.panel = window
        return window
    }

    private func configure(_ scroll: NSScrollView, _ text: NSTextView, editable: Bool = false) {
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 12
        scroll.layer?.masksToBounds = true
        text.isEditable = editable
        text.isSelectable = true
        text.isRichText = false
        text.allowsUndo = editable
        text.font = .systemFont(ofSize: 15)
        text.textColor = .labelColor
        text.backgroundColor = .textBackgroundColor
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 10, height: 12)
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
    }
}
