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

    @Test func nativeToolbarFitsAtMinimumWidthAndKeepsHelpAvailable() throws {
        _ = NSApplication.shared
        let controller = OCRResultPanelController()
        controller.showLoading()
        let window = try #require(controller.panel)
        defer { window.close() }
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
        let toolbar = try #require(window.toolbar)
        #expect(window.toolbarStyle == .unified)
        let picker = try #require(controller.layoutPicker)
        for _ in 0..<2 {
            #expect(picker.isHidden)
            controller.show(output: OCRTextLayout.prepare([OCRLine(text: "Test", normalizedBounds: .zero, confidence: 1)]))
            window.layoutIfNeeded()
            let items = try #require(toolbar.visibleItems)
            #expect(items.filter { $0.view === picker }.count == 1)
            #expect(!picker.isHiddenOrHasHiddenAncestor && picker.window === window)
            #expect(picker.frame.width >= picker.fittingSize.width - 1)
            let help = try #require(items.first { $0.action == #selector(FeatureGuide.replay) })
            #expect(help.target === controller.guide && help.isEnabled)
            let editor = try #require(window.initialFirstResponder as? NSTextView)
            let scroll = try #require(editor.enclosingScrollView)
            #expect(scroll.convert(scroll.bounds, to: nil).maxY <= window.contentLayoutRect.maxY)
            controller.showRecognitionMessage("没有识别到文字", isError: false)
            #expect(picker.isHidden)
            #expect(toolbar.visibleItems?.contains { $0.action == #selector(FeatureGuide.replay) } == true)
            controller.showLoading()
        }
    }

    @Test func extractionOffersOnlyCopyAtMinimumWidth() throws {
        _ = NSApplication.shared
        let controller = ResultActions().ocrResultPanel
        controller.show(output: OCRTextLayout.prepare([OCRLine(text: "Test", normalizedBounds: .zero, confidence: 1)]))
        let panel = try #require(controller.panel)
        defer { panel.close() }
        panel.setContentSize(panel.minSize)
        panel.layoutIfNeeded()
        let root = try #require(panel.contentView)
        let actions = root.allButtons.filter { $0.target === controller }
        #expect(actions.map(\.title) == ["复制全文"])
        let copy = try #require(actions.first { $0.title == "复制全文" })
        let frame = copy.convert(copy.bounds, to: root)
        #expect(root.bounds.contains(frame) && frame.midX > root.bounds.midX)
        #expect(!controller.guide.availablePages.contains { $0.message.contains("翻译") })
    }

    @Test func copyButtonUsesEditedText() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = OCRResultPanelController(pasteboard: board)
        controller.show(output: OCRTextLayout.prepare([OCRLine(text: "Test", normalizedBounds: .zero, confidence: 1)]))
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
    }

    @Test func switchingLayoutKeepsBothDraftsAndResetsOnNewCapture() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = OCRResultPanelController(pasteboard: board)
        let line = OCRLine(text: "校正", normalizedBounds: .zero, confidence: 1, originalText: "初读")
        controller.show(output: OCRTextLayout.prepare([line]))
        let panel = try #require(controller.panel)
        defer { panel.close() }
        let picker = try #require(controller.layoutPicker)
        panel.setContentSize(panel.minSize)
        panel.layoutIfNeeded()
        #expect(!picker.isHidden && picker.frame.width >= picker.fittingSize.width - 1)
        #expect(picker.selectedSegment == 1 && controller.originalText == "校正")
        controller.setOriginalTextForTesting("编辑的智能版")
        picker.selectedSegment = 0
        #expect(picker.sendAction(picker.action, to: picker.target))
        #expect(controller.originalText == "初读")
        controller.setOriginalTextForTesting("编辑的原始版")
        let copy = try #require(panel.contentView?.allButtons.first { $0.keyEquivalent == "\r" })
        #expect(copy.sendAction(copy.action, to: copy.target))
        #expect(board.string(forType: .string) == "编辑的原始版")
        picker.selectedSegment = 1
        #expect(picker.sendAction(picker.action, to: picker.target))
        #expect(copy.sendAction(copy.action, to: copy.target))
        #expect(board.string(forType: .string) == "编辑的智能版")
        picker.selectedSegment = 0
        #expect(picker.sendAction(picker.action, to: picker.target))
        #expect(controller.originalText == "编辑的原始版")
        controller.showLoading()
        #expect(picker.isHidden && controller.originalText.isEmpty)
        controller.show(output: OCRTextLayout.prepare([line]))
        #expect(controller.originalText == "校正" && picker.selectedSegment == 1)
    }
}

private extension NSView {
    var allButtons: [NSButton] {
        if let button = self as? NSButton { return [button] }
        return subviews.flatMap(\.allButtons)
    }
}
