import AppKit
import CoreGraphics
import LumaCore

extension CaptureAsset {
    var redactionLabel: String? {
        if hasRedactedExport == true { return redactedFromID == nil ? L10n.text("打码前原图") : L10n.text("较早打码版") }
        return redactedFromID == nil ? nil : L10n.text("打码版")
    }

    var previewTitle: String {
        guard let redactionLabel else { return mode.displayName }
        return "\(mode.displayName) · \(redactionLabel)"
    }
}

@MainActor
final class ResultActions {
    private enum ResultActionError: LocalizedError {
        case missingFile

        var errorDescription: String? {
            switch self {
            case .missingFile:
                return L10n.text("截图文件不存在或无法读取。请重新截图。")
            }
        }
    }

    // A pin, preview or latestAsset can still hold a snapshot from before the export.
    private(set) var redactionSources = Set<UUID>()
    private let confirmEarlierVersion: @MainActor (CaptureAsset, OriginalAction) -> Bool
    private let imagePasteboard: NSPasteboard
    private let chooseSaveURL: @MainActor (CaptureAsset) -> URL?
    private var exports: [UUID: UUID] = [:]
    private var pendingCopy: Progress?
    var activeExportAssets: Set<UUID> { Set(exports.values) }
    private let recognition: SharedRecognition
    private let makeOCRPanel: () -> OCRResultPanelController
    private let makeTranslationPanel: () -> TranslationResultPanelController
    private var openOCRPanel: OCRResultPanelController?
    private var openTranslationPanel: TranslationResultPanelController?

    var ocrResultPanel: OCRResultPanelController {
        if let openOCRPanel { return openOCRPanel }
        let panel = makeOCRPanel()
        panel.setOnClose { [weak self, weak panel] in
            guard let self, openOCRPanel === panel else { return }
            cancelPendingOCR()
            openOCRPanel = nil
            if openTranslationPanel == nil { recognition.clear() }
        }
        openOCRPanel = panel
        return panel
    }

    var translationResultPanel: TranslationResultPanelController {
        if let openTranslationPanel { return openTranslationPanel }
        let panel = makeTranslationPanel()
        panel.setOnClose { [weak self, weak panel] in
            guard let self, openTranslationPanel === panel else { return }
            cancelPendingTranslationPreparation()
            openTranslationPanel = nil
            if openOCRPanel == nil { recognition.clear() }
        }
        openTranslationPanel = panel
        return panel
    }

    private(set) var ocrTask: Task<Void, Never>?
    private var ocrRequestID = UUID()
    private var ocrImage: SharedRecognition.Key?
    var activeTextAssets: Set<UUID> {
        Set([ocrImage?.id, inFlightImage?.id, openTranslationPanel?.imageSource?.id].compactMap { $0 })
    }
    private(set) var translationPreparationTask: Task<Void, Never>?
    private var translationPreparationRequestID = UUID()
    private var inFlightImage: SharedRecognition.Key?

    init(
        onOpenTranslationSettings: (() -> Void)? = nil,
        ocrService: any OCRRecognizing = VisionOCRService(),
        ocrResultPanel: OCRResultPanelController? = nil,
        translationResultPanel: TranslationResultPanelController? = nil,
        imagePasteboard: NSPasteboard = .general,
        chooseSaveURL: @escaping @MainActor (CaptureAsset) -> URL? = ResultActions.chooseSaveDestination,
        confirmEarlierVersion: @escaping @MainActor (CaptureAsset, OriginalAction) -> Bool = ResultActions.confirmExport
    ) {
        self.imagePasteboard = imagePasteboard
        self.chooseSaveURL = chooseSaveURL
        self.confirmEarlierVersion = confirmEarlierVersion
        self.recognition = SharedRecognition(service: ocrService)
        makeOCRPanel = { ocrResultPanel ?? OCRResultPanelController() }
        makeTranslationPanel = {
            translationResultPanel ?? TranslationResultPanelController(onOpenSettings: onOpenTranslationSettings)
        }
    }

    func protectRedactionSource(_ id: UUID) {
        redactionSources.insert(id)
    }

    func forgetRemovedSources(_ ids: Set<UUID>) {
        redactionSources.subtract(ids)
        recognition.clear(removing: ids)
    }

    enum OriginalAction {
        case copy, save, translate

        var title: String {
            switch self {
            case .copy: L10n.text("复制")
            case .save: L10n.text("保存")
            case .translate: L10n.text("翻译")
            }
        }
    }

    private func allowExport(_ asset: CaptureAsset, action: OriginalAction) -> Bool {
        guard asset.hasRedactedExport == true || redactionSources.contains(asset.id) else { return true }
        return confirmEarlierVersion(asset, action)
    }

    private static func confirmExport(_ asset: CaptureAsset, action: OriginalAction) -> Bool {
        let version = asset.redactedFromID == nil ? L10n.text("打码前的原图") : L10n.text("较早的打码版本")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("仍要\(action.title)\(version)？")
        alert.informativeText = L10n.text("这张图不包含后续添加的遮蔽，可能显示敏感信息。请确认图片内容后再操作。")
        if action == .translate {
            alert.informativeText += L10n.text("使用第三方翻译时，识别出的原文会发送到该服务。")
        }
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: L10n.text("仍然\(action.title)"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func refreshTranslationSettings() {
        openTranslationPanel?.refreshTranslationSettings(resetTargetLanguage: true)
    }

    @discardableResult
    func copyImage(asset: CaptureAsset) async -> Bool {
        await exportImage(asset, document: .init(), action: .copy)
    }

    @discardableResult
    func saveImage(asset: CaptureAsset) async -> Bool {
        await exportImage(asset, document: .init(), action: .save)
    }

    private static func chooseSaveDestination(_ asset: CaptureAsset) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Luma-\(asset.id.uuidString.prefix(6)).png"
        if let defaultDirectory = GeneralSettings.load().resolvedSaveDirectoryURL() {
            panel.directoryURL = defaultDirectory
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    enum ExportAction {
        case copy, save

        var originalAction: OriginalAction { self == .copy ? .copy : .save }
    }

    func exportImage(_ asset: CaptureAsset, document: RedactionDocument, action: ExportAction) async -> Bool {
        guard !Task.isCancelled else { return false }
        let token = UUID()
        exports[token] = asset.id
        defer { exports[token] = nil }
        guard !document.items.isEmpty || allowExport(asset, action: action.originalAction) else { return false }
        // Select the destination before reading the file or rendering a derivative.
        let destination = action == .save ? chooseSaveURL(asset) : nil
        guard !Task.isCancelled, action == .copy || destination != nil else { return false }
        let feedback = ImageExportProgress()
        let progress = feedback.progress
        let changeCount: Int
        if action == .copy {
            pendingCopy?.cancel()
            pendingCopy = progress
            changeCount = imagePasteboard.changeCount
        } else {
            changeCount = 0
        }
        defer {
            if pendingCopy === progress { pendingCopy = nil }
            feedback.close()
        }
        feedback.showIfNeeded(title: action == .copy ? L10n.text("正在复制截图…") : L10n.text("正在保存截图…"))
        do {
            try await feedback.perform {
                if let destination {
                    try await ImageExportWorker.shared.validateDestination(destination, protecting: asset.fileURL)
                }
                try await RedactionRenderer.withExportedAsset(asset, document: document) { rendered in
                    guard let url = rendered.fileURL else { throw ResultActionError.missingFile }
                    if let destination {
                        try await ImageExportWorker.shared.save(url, to: destination, progress: progress)
                    } else {
                        try await ImageExportWorker.shared.copy(url, to: self.imagePasteboard.name.rawValue,
                                                                changeCount: changeCount, progress: progress)
                    }
                }
            }
            return true
        } catch {
            if !Task.isCancelled && !progress.isCancelled && !(error is CancellationError) {
                feedback.close()
                showError(title: L10n.text("\(action.originalAction.title)失败"), message: error.localizedDescription)
            }
            return false
        }
    }

    func recognizeText(asset: CaptureAsset) {
        if let ocrImage, ocrImage.id == asset.id, ocrImage.url == asset.fileURL {
            ocrResultPanel.bringToFront()
            return
        }

        cancelPendingOCR()
        let requestID = ocrRequestID
        ocrResultPanel.showLoading()

        guard let url = asset.fileURL else {
            ocrImage = nil
            ocrTask = nil
            ocrResultPanel.showRecognitionMessage(ResultActionError.missingFile.localizedDescription, isError: true)
            return
        }

        let key = SharedRecognition.Key(id: asset.id, url: url)
        ocrImage = key
        let work = recognition.request(key, reader: requestID)
        ocrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let output = try await work.value
                recognition.release(requestID, output: output)
                try Task.checkCancellation()
                guard requestID == ocrRequestID else { return }
                ocrTask = nil
                guard output.smart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    ocrImage = nil
                    ocrResultPanel.showRecognitionMessage(L10n.text("没有识别到文字，请尝试更清晰或更大的截图。"), isError: false)
                    return
                }
                ocrResultPanel.show(output: output)
            } catch {
                recognition.release(requestID)
                guard !Task.isCancelled, requestID == ocrRequestID else { return }
                ocrImage = nil
                ocrTask = nil
                ocrResultPanel.showRecognitionMessage(L10n.text("OCR 失败：\(error.localizedDescription)"), isError: true)
            }
        }
    }

    func translateImage(asset: CaptureAsset) {
        if let inFlightImage, inFlightImage.id == asset.id, inFlightImage.url == asset.fileURL {
            translationResultPanel.bringToFront()
            return
        }

        guard allowExport(asset, action: .translate) else { return }
        cancelPendingTranslationPreparation()
        let requestID = translationPreparationRequestID
        translationResultPanel.showLoading()

        guard let url = asset.fileURL else {
            inFlightImage = nil
            translationPreparationTask = nil
            translationResultPanel.showPreparationMessage(ResultActionError.missingFile.localizedDescription, isError: true)
            return
        }

        let key = SharedRecognition.Key(id: asset.id, url: url)
        if ocrImage == key, let panel = openOCRPanel, !panel.isRecognizing {
            let text = panel.originalText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                translationResultPanel.showPreparationMessage(L10n.text("当前原文为空，请先输入文字。"), isError: false)
                return
            }
            let source = panel.currentBounds.map { TranslationImageSource(id: key.id, url: key.url, bounds: $0) }
            translationResultPanel.showPreparedSource(text, image: source)
            return
        }
        inFlightImage = key
        let work = recognition.request(key, reader: requestID)
        translationPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let output = try await work.value
                recognition.release(requestID, output: output)
                try Task.checkCancellation()
                guard requestID == translationPreparationRequestID else { return }
                inFlightImage = nil
                translationPreparationTask = nil
                guard output.smart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    translationResultPanel.showPreparationMessage(L10n.text("没有识别到可翻译的文字，请尝试更清晰或更大的截图。"), isError: false)
                    return
                }
                let source = TranslationImageSource(id: asset.id, url: url, bounds: output.smartBounds)
                translationResultPanel.showPreparedSource(output.smart, image: source)
            } catch {
                recognition.release(requestID)
                guard !Task.isCancelled, requestID == translationPreparationRequestID else { return }
                inFlightImage = nil
                translationPreparationTask = nil
                translationResultPanel.showPreparationMessage(L10n.text("提取截图文字失败：\(error.localizedDescription)"), isError: true)
            }
        }
    }

    private func cancelPendingOCR() {
        recognition.release(ocrRequestID)
        ocrTask?.cancel()
        ocrTask = nil
        ocrImage = nil
        ocrRequestID = UUID()
    }

    private func cancelPendingTranslationPreparation() {
        recognition.release(translationPreparationRequestID)
        translationPreparationTask?.cancel()
        translationPreparationTask = nil
        inFlightImage = nil
        translationPreparationRequestID = UUID()
    }

    func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
