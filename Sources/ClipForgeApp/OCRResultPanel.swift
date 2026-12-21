import AppKit
import ClipForgeCore
import Translation

@MainActor
final class OCRResultPanelController: NSObject {
    private var panel: NSPanel?
    private var originalText = ""
    private var originalTextView: NSTextView?
    private var translationTextView: NSTextView?

    func show(lines: [OCRLine]) {
        originalText = lines.map(\.text).joined(separator: "\n")
        let panel = makePanelIfNeeded()
        originalTextView?.string = originalText
        translationTextView?.string = "点击“翻译为英文”获取结果。"
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func copyOriginal() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(originalText, forType: .string)
    }

    @objc private func translateToEnglish() {
        guard #available(macOS 26.0, *) else {
            translationTextView?.string = "当前 SDK 的系统翻译接口需要 macOS 26 或更高版本。"
            return
        }

        let text = originalText
        translationTextView?.string = "翻译中…"
        Task { @MainActor in
            do {
                translationTextView?.string = try await SystemTranslationService().translateToEnglish(text)
            } catch {
                translationTextView?.string = "翻译失败：\(error.localizedDescription)"
            }
        }
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "ClipForge OCR"
        panel.isReleasedWhenClosed = false
        panel.minSize = CGSize(width: 420, height: 360)

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 560, height: 520))
        let stack = NSStackView(frame: root.bounds.insetBy(dx: 20, dy: 20))
        stack.orientation = .vertical
        stack.spacing = 12
        stack.autoresizingMask = [.width, .height]

        let originalLabel = NSTextField(labelWithString: "原文")
        let originalTextView = makeTextView()
        let translationLabel = NSTextField(labelWithString: "译文")
        let translationTextView = makeTextView()
        let copyButton = NSButton(title: "复制原文", target: self, action: #selector(copyOriginal))
        let translateButton = NSButton(title: "翻译为英文", target: self, action: #selector(translateToEnglish))
        let buttonStack = NSStackView(views: [copyButton, translateButton])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8

        stack.addArrangedSubview(originalLabel)
        stack.addArrangedSubview(originalTextView)
        stack.addArrangedSubview(translationLabel)
        stack.addArrangedSubview(translationTextView)
        stack.addArrangedSubview(buttonStack)
        originalTextView.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        translationTextView.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        root.addSubview(stack)
        panel.contentView = root

        self.originalTextView = originalTextView
        self.translationTextView = translationTextView
        self.panel = panel
        return panel
    }

    private func makeTextView() -> NSTextView {
        let textView = NSTextView(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width, .height]
        return textView
    }
}

@available(macOS 26.0, *)
struct SystemTranslationService {
    func translateToEnglish(_ text: String) async throws -> String {
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: "zh-Hans"),
            target: Locale.Language(identifier: "en")
        )
        let response = try await session.translate(text)
        return response.targetText
    }
}
