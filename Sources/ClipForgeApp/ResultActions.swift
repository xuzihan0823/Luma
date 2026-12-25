import AppKit
import CoreGraphics
import ClipForgeCore

extension CaptureAsset {
    var redactionLabel: String? {
        if hasRedactedExport == true { return redactedFromID == nil ? "打码前原图" : "较早打码版" }
        return redactedFromID == nil ? nil : "打码版"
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
        case clipboardWriteFailed

        var errorDescription: String? {
            switch self {
            case .missingFile:
                return "截图文件不存在或无法读取。请重新截图。"
            case .clipboardWriteFailed:
                return "无法写入系统剪贴板。"
            }
        }
    }

    // A pin, preview or latestAsset can still hold a snapshot from before the export.
    private var redactionSources = Set<UUID>()
    private let confirmEarlierVersion: @MainActor (CaptureAsset, String) -> Bool
    private let imagePasteboard: NSPasteboard
    private let ocrService: any OCRRecognizing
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
        }
        openTranslationPanel = panel
        return panel
    }

    private(set) var ocrTask: Task<Void, Never>?
    private var ocrRequestID = UUID()
    private var ocrAssetID: UUID?
    var activeTextAssets: Set<UUID> {
        Set([ocrAssetID, inFlightTranslationAssetID, openTranslationPanel?.imageSource?.id].compactMap { $0 })
    }
    private(set) var translationPreparationTask: Task<Void, Never>?
    private var translationPreparationRequestID = UUID()
    private var inFlightTranslationAssetID: UUID?

    init(
        onOpenTranslationSettings: (() -> Void)? = nil,
        ocrService: any OCRRecognizing = VisionOCRService(),
        ocrResultPanel: OCRResultPanelController? = nil,
        translationResultPanel: TranslationResultPanelController? = nil,
        imagePasteboard: NSPasteboard = .general,
        confirmEarlierVersion: @escaping @MainActor (CaptureAsset, String) -> Bool = ResultActions.confirmExport
    ) {
        self.imagePasteboard = imagePasteboard
        self.confirmEarlierVersion = confirmEarlierVersion
        self.ocrService = ocrService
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
    }

    private func allowExport(_ asset: CaptureAsset, action: String) -> Bool {
        guard asset.hasRedactedExport == true || redactionSources.contains(asset.id) else { return true }
        return confirmEarlierVersion(asset, action)
    }

    private static func confirmExport(_ asset: CaptureAsset, action: String) -> Bool {
        let version = asset.redactedFromID == nil ? "打码前的原图" : "较早的打码版本"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "仍要\(action)\(version)？"
        alert.informativeText = "这张图不包含后续添加的遮蔽，可能显示敏感信息。请确认图片内容后再操作。"
        if action == "翻译" {
            alert.informativeText += "使用第三方翻译时，识别出的原文会发送到该服务。"
        }
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "仍然\(action)")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func refreshTranslationSettings() {
        openTranslationPanel?.refreshTranslationSettings(resetTargetLanguage: true)
    }

    @discardableResult
    func copyImage(asset: CaptureAsset) -> Bool {
        guard allowExport(asset, action: "复制") else { return false }
        do {
            let data = try imageData(asset: asset)
            imagePasteboard.clearContents()
            guard imagePasteboard.setData(data, forType: .png) else {
                throw ResultActionError.clipboardWriteFailed
            }
            return true
        } catch {
            showError(title: "复制失败", message: error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func saveImage(asset: CaptureAsset) -> Bool {
        guard allowExport(asset, action: "保存") else { return false }
        do {
            let data = try imageData(asset: asset)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "Luma-\(asset.id.uuidString.prefix(6)).png"
            if let defaultDirectory = GeneralSettings.load().resolvedSaveDirectoryURL() {
                panel.directoryURL = defaultDirectory
            }
            guard panel.runModal() == .OK, let url = panel.url else { return false }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            showError(title: "保存失败", message: error.localizedDescription)
            return false
        }
    }

    // This nonisolated async call runs on the generic executor. Keep request
    // identity and cancellation checks around it, just as for Vision itself.
    private nonisolated static func prepareOCR(_ lines: [OCRLine]) async throws -> OCRTextLayout.Output {
        try Task.checkCancellation()
        return OCRTextLayout.prepare(lines)
    }

    func recognizeText(asset: CaptureAsset) {
        if ocrAssetID == asset.id, ocrTask != nil {
            ocrResultPanel.bringToFront()
            return
        }

        ocrTask?.cancel()
        let requestID = UUID()
        ocrRequestID = requestID
        ocrAssetID = asset.id
        ocrResultPanel.showLoading()

        guard let url = asset.fileURL else {
            ocrAssetID = nil
            ocrTask = nil
            ocrResultPanel.showRecognitionMessage(ResultActionError.missingFile.localizedDescription, isError: true)
            return
        }

        ocrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let lines = try await ocrService.recognize(fileURL: url)
                let output = try await Self.prepareOCR(lines)
                try Task.checkCancellation()
                guard requestID == ocrRequestID else { return }
                ocrTask = nil
                guard output.smart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    ocrAssetID = nil
                    ocrResultPanel.showRecognitionMessage("没有识别到文字，请尝试更清晰或更大的截图。", isError: false)
                    return
                }
                ocrResultPanel.show(output: output)
            } catch {
                guard !(error is CancellationError), requestID == ocrRequestID else { return }
                ocrAssetID = nil
                ocrTask = nil
                ocrResultPanel.showRecognitionMessage("OCR 失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func translateImage(asset: CaptureAsset) {
        if inFlightTranslationAssetID == asset.id, translationPreparationTask != nil {
            translationResultPanel.bringToFront()
            return
        }

        guard allowExport(asset, action: "翻译") else { return }
        translationPreparationTask?.cancel()
        let requestID = UUID()
        translationPreparationRequestID = requestID
        inFlightTranslationAssetID = asset.id
        translationResultPanel.showLoading()

        guard let url = asset.fileURL else {
            inFlightTranslationAssetID = nil
            translationPreparationTask = nil
            translationResultPanel.showPreparationMessage(ResultActionError.missingFile.localizedDescription, isError: true)
            return
        }

        translationPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let lines = try await ocrService.recognize(fileURL: url)
                let output = try await Self.prepareOCR(lines)
                try Task.checkCancellation()
                guard requestID == translationPreparationRequestID else { return }
                inFlightTranslationAssetID = nil
                translationPreparationTask = nil
                guard output.smart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    translationResultPanel.showPreparationMessage("没有识别到可翻译的文字，请尝试更清晰或更大的截图。", isError: false)
                    return
                }
                let source = TranslationImageSource(id: asset.id, url: url, bounds: output.smartBounds)
                translationResultPanel.showPreparedSource(output.smart, image: source)
            } catch {
                guard !(error is CancellationError), requestID == translationPreparationRequestID else { return }
                inFlightTranslationAssetID = nil
                translationPreparationTask = nil
                translationResultPanel.showPreparationMessage("提取截图文字失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func cancelPendingOCR() {
        ocrTask?.cancel()
        ocrTask = nil
        ocrAssetID = nil
        ocrRequestID = UUID()
    }

    private func cancelPendingTranslationPreparation() {
        translationPreparationTask?.cancel()
        translationPreparationTask = nil
        inFlightTranslationAssetID = nil
        translationPreparationRequestID = UUID()
    }

    private func imageData(asset: CaptureAsset) throws -> Data {
        guard let url = asset.fileURL else { throw ResultActionError.missingFile }
        do {
            let data = try Data(contentsOf: url)
            guard data.isEmpty == false else { throw ResultActionError.missingFile }
            return data
        } catch let error as ResultActionError {
            throw error
        } catch {
            throw ResultActionError.missingFile
        }
    }

    func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
