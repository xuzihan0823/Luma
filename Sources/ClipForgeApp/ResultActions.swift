import AppKit
import CoreGraphics
import ImageIO
import ClipForgeCore

@MainActor
final class ResultActions {
    private enum ResultActionError: LocalizedError {
        case missingFile
        case unreadableImage
        case clipboardWriteFailed

        var errorDescription: String? {
            switch self {
            case .missingFile:
                return "截图文件不存在或无法读取。请重新截图。"
            case .unreadableImage:
                return "截图文件不是有效的 PNG 图像。请重新截图。"
            case .clipboardWriteFailed:
                return "无法写入系统剪贴板。"
            }
        }
    }

    private let ocrService = VisionOCRService()
    private let ocrResultPanel = OCRResultPanelController()
    private var ocrTask: Task<Void, Never>?
    private var ocrRequestID = UUID()

    func copyImage(asset: CaptureAsset) {
        do {
            let data = try imageData(asset: asset)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setData(data, forType: .png) else {
                throw ResultActionError.clipboardWriteFailed
            }
        } catch {
            showError(title: "复制失败", message: error.localizedDescription)
        }
    }

    func saveImage(asset: CaptureAsset) {
        do {
            let data = try imageData(asset: asset)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "ClipForge-\(asset.id.uuidString.prefix(6)).png"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
        } catch {
            showError(title: "保存失败", message: error.localizedDescription)
        }
    }

    func recognizeText(asset: CaptureAsset) {
        ocrTask?.cancel()
        let requestID = UUID()
        ocrRequestID = requestID
        ocrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let image = try image(asset: asset)
                let lines = try await ocrService.recognize(image: image)
                try Task.checkCancellation()
                guard requestID == ocrRequestID else { return }
                let text = lines.map(\.text).joined(separator: "\n")
                guard text.isEmpty == false else {
                    showError(title: "没有识别到文字", message: "请尝试更清晰或更大的截图。")
                    return
                }
                ocrResultPanel.show(lines: lines)
            } catch {
                guard !(error is CancellationError), requestID == ocrRequestID else { return }
                showError(title: "OCR 失败", message: error.localizedDescription)
            }
        }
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

    private func image(asset: CaptureAsset) throws -> CGImage {
        guard let url = asset.fileURL else { throw ResultActionError.missingFile }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ResultActionError.unreadableImage
        }
        return image
    }

    private func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
