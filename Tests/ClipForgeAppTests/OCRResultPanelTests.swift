import AppKit
import ClipForgeCore
import Testing
@testable import ClipForgeApp

@MainActor
struct OCRResultPanelTests {
    @Test func glassPanelRetainsEditorAndGuideAcrossResizing() throws {
        _ = NSApplication.shared
        let controller = OCRResultPanelController()
        controller.showLoading()
        let panel = try #require(controller.panel)
        defer { panel.close() }
        #expect(!panel.isOpaque && panel.titlebarAppearsTransparent)
        if #available(macOS 26, *) {
            #expect(panel.contentView is NSGlassEffectView)
        } else {
            #expect(panel.contentView is NSVisualEffectView)
        }
        let editor = try #require(panel.initialFirstResponder as? NSTextView)
        let scroll = try #require(editor.enclosingScrollView)
        #expect(!editor.drawsBackground && !scroll.drawsBackground)
        #expect(!editor.isEditable)
        let width = scroll.bounds.width
        panel.setContentSize(panel.minSize)
        controller.showRecognitionMessage("没有识别到文字，请尝试更清晰或更大的截图。", isError: false)
        #expect(editor.isEditable && editor.string.isEmpty)
        #expect(scroll.bounds.width > 300 && scroll.bounds.width < width)
        #expect(scroll.bounds.height >= 120)
        #expect(controller.guide.availablePages.map(\.target) == [.source, .actions])
    }

    @Test func copyButtonAndTranslationUseEditedText() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var translated: String?
        let controller = OCRResultPanelController(pasteboard: board, onTranslateText: { translated = $0 })
        controller.show(lines: [OCRLine(text: "Test", normalizedBounds: .zero, confidence: 1)])
        let panel = try #require(controller.panel)
        defer { panel.close() }
        controller.setOriginalTextForTesting("已校对\nTest")
        let copy = try #require(panel.contentView?.allButtons.first { $0.keyEquivalent == "\r" })
        #expect(copy.keyEquivalentModifierMask.contains(.command))
        if #available(macOS 26, *) {
            #expect(copy.bezelStyle == .glass)
        }
        #expect(copy.isEnabled)
        #expect(copy.sendAction(copy.action, to: copy.target))
        #expect(board.string(forType: .string) == "已校对\nTest")
        #expect(translated == nil)
        controller.sendToTranslation()
        #expect(translated == "已校对\nTest")
    }
}

private extension NSView {
    var allButtons: [NSButton] {
        if let button = self as? NSButton { return [button] }
        return subviews.flatMap(\.allButtons)
    }
}
