import ClipForgeCore
import CoreGraphics
import Testing

/// Helper to build Vision bottom-left normalized bounds from top-left coordinates.
private func ocrBox(_ text: String, x: Double, top: Double, width: Double, height: Double) -> OCRLine {
    OCRLine(
        text: text,
        normalizedBounds: CGRect(x: x, y: 1 - top - height, width: width, height: height),
        confidence: 0.98
    )
}

@Suite("OCRTextLayout")
struct OCRTextLayoutTests {
    @Test("Merges soft-wrapped English paragraphs, de-hyphenates words, and preserves headings and paragraph gaps")
    func englishParagraphsAndHeading() {
        let lines = [
            ocrBox("Capture Pipeline", x: 0.08, top: 0.06, width: 0.34, height: 0.045),
            ocrBox("When a screenshot is captured on macOS, the region selector freezes the", x: 0.08, top: 0.14, width: 0.84, height: 0.028),
            ocrBox("display frame first so dynamic animations stay sharp. It uses a compre-", x: 0.08, top: 0.178, width: 0.84, height: 0.028),
            ocrBox("hensive cropper", x: 0.08, top: 0.216, width: 0.22, height: 0.028),
            ocrBox("for multi-display layouts.", x: 0.31, top: 0.216, width: 0.30, height: 0.028),
            ocrBox("After cropping, Luma extracts readable text", x: 0.08, top: 0.29, width: 0.56, height: 0.028),
            ocrBox("if you need to copy or translate it.", x: 0.08, top: 0.328, width: 0.44, height: 0.028),
        ]

        let output = OCRTextLayout.prepare(lines)
        let result = output.smart
        #expect(output.originalBounds.count == 6)
        #expect(output.smartBounds.count == 3)
        #expect(abs(output.smartBounds[1].minY - 0.14) < 0.00001)
        #expect(abs(output.smartBounds[1].maxY - 0.244) < 0.00001)
        #expect(abs(output.smartBounds[2].maxY - 0.356) < 0.00001)
        let expected = """
        Capture Pipeline

        When a screenshot is captured on macOS, the region selector freezes the display frame first so dynamic animations stay sharp. It uses a comprehensive cropper for multi-display layouts.

        After cropping, Luma extracts readable text if you need to copy or translate it.
        """
        #expect(result == expected)
    }

    @Test("Merges Chinese wrapped paragraphs without spurious spaces and detects first-line indentation")
    func chineseParagraphsAndIndent() {
        let lines = [
            ocrBox("当用户在 macOS 上框选截图区域时，应用会先冻结当前画面，", x: 0.14, top: 0.10, width: 0.78, height: 0.03),
            ocrBox("确保动态视频和弹窗内容保持清晰，随后在本地完成文字识别。", x: 0.08, top: 0.14, width: 0.84, height: 0.03),
            ocrBox("识别结果会自动按版面重组为连续段落，方便复制或翻译。", x: 0.14, top: 0.18, width: 0.72, height: 0.03),
        ]

        let result = OCRTextLayout.reconstruct(from: lines)
        let expected = """
        当用户在 macOS 上框选截图区域时，应用会先冻结当前画面，确保动态视频和弹窗内容保持清晰，随后在本地完成文字识别。

        识别结果会自动按版面重组为连续段落，方便复制或翻译。
        """
        #expect(result == expected)
    }

    @Test("Clusters out-of-order same-row fragments left to right")
    func sameRowFragmentOrdering() {
        let lines = [
            ocrBox("Connected", x: 0.26, top: 0.10, width: 0.16, height: 0.03),
            ocrBox("Status:", x: 0.08, top: 0.102, width: 0.15, height: 0.03),
            ocrBox("v2.4", x: 0.44, top: 0.099, width: 0.08, height: 0.03),
        ]

        #expect(OCRTextLayout.reconstruct(from: lines) == "Status: Connected v2.4")
    }

    @Test("Preserves bullet and numbered lists while merging wrapped hanging-indent continuations")
    func listsAndHangingIndents() {
        let lines = [
            ocrBox("- First item explains how screen recording works when multiple", x: 0.08, top: 0.10, width: 0.82, height: 0.028),
            ocrBox("monitors are arranged vertically.", x: 0.11, top: 0.136, width: 0.42, height: 0.028),
            ocrBox("- Second item stays on its own line.", x: 0.08, top: 0.172, width: 0.46, height: 0.028),
            ocrBox("1. Open System Settings.", x: 0.08, top: 0.208, width: 0.34, height: 0.028),
            ocrBox("2. Grant permission and relaunch.", x: 0.08, top: 0.244, width: 0.44, height: 0.028),
        ]

        let expected = """
        - First item explains how screen recording works when multiple monitors are arranged vertically.
        - Second item stays on its own line.
        1. Open System Settings.
        2. Grant permission and relaunch.
        """
        #expect(OCRTextLayout.reconstruct(from: lines) == expected)
    }

    @Test("Keeps short stacked menu and UI labels on separate lines")
    func shortStackedMenuItemsStaySeparate() {
        let chineseMenu = [
            ocrBox("区域截图", x: 0.10, top: 0.10, width: 0.18, height: 0.03),
            ocrBox("全屏截图", x: 0.10, top: 0.145, width: 0.18, height: 0.03),
            ocrBox("窗口截图", x: 0.10, top: 0.19, width: 0.18, height: 0.03),
        ]
        #expect(OCRTextLayout.reconstruct(from: chineseMenu) == "区域截图\n全屏截图\n窗口截图")

        let englishTabs = [
            ocrBox("General", x: 0.08, top: 0.10, width: 0.14, height: 0.03),
            ocrBox("Shortcuts", x: 0.08, top: 0.145, width: 0.16, height: 0.03),
            ocrBox("Translation", x: 0.08, top: 0.19, width: 0.18, height: 0.03),
        ]
        #expect(OCRTextLayout.reconstruct(from: englishTabs) == "General\nShortcuts\nTranslation")
    }

    @Test("Splits sidebar and main content into separate columns without interleaving")
    func sidebarAndMainColumnLayout() {
        let lines = [
            // Full-width top header
            ocrBox("Luma Documentation — Getting Started Guide", x: 0.05, top: 0.04, width: 0.85, height: 0.04),
            // Left sidebar
            ocrBox("Overview", x: 0.05, top: 0.14, width: 0.14, height: 0.028),
            ocrBox("Permissions", x: 0.05, top: 0.185, width: 0.16, height: 0.028),
            ocrBox("Translation", x: 0.05, top: 0.23, width: 0.16, height: 0.028),
            // Right main prose (interleaved in raw input order)
            ocrBox("Luma captures your screen without stealing focus from active apps", x: 0.30, top: 0.14, width: 0.64, height: 0.028),
            ocrBox("and keeps all redaction edits non-destructive until export.", x: 0.30, top: 0.178, width: 0.56, height: 0.028),
        ]

        let result = OCRTextLayout.reconstruct(from: lines)
        let expected = """
        Luma Documentation — Getting Started Guide

        Overview
        Permissions
        Translation

        Luma captures your screen without stealing focus from active apps and keeps all redaction edits non-destructive until export.
        """
        #expect(result == expected)
    }

    @Test("Keeps compact two-column key-value tables row by row")
    func compactKeyValueTableStaysRowByRow() {
        let lines = [
            ocrBox("Mode", x: 0.10, top: 0.10, width: 0.10, height: 0.03),
            ocrBox("Region", x: 0.45, top: 0.10, width: 0.14, height: 0.03),
            ocrBox("Resolution", x: 0.10, top: 0.15, width: 0.16, height: 0.03),
            ocrBox("1200 x 600", x: 0.45, top: 0.15, width: 0.20, height: 0.03),
            ocrBox("Scale", x: 0.10, top: 0.20, width: 0.10, height: 0.03),
            ocrBox("2x Retina", x: 0.45, top: 0.20, width: 0.18, height: 0.03),
        ]

        let expected = """
        Mode  Region
        Resolution  1200 x 600
        Scale  2x Retina
        """
        #expect(OCRTextLayout.reconstruct(from: lines) == expected)
    }

    @Test("Preserves line breaks in code snippets")
    func codeSnippetPreservesLineBreaks() {
        let lines = [
            ocrBox("import Foundation", x: 0.08, top: 0.10, width: 0.30, height: 0.028),
            ocrBox("func greet(name: String) -> String {", x: 0.08, top: 0.138, width: 0.56, height: 0.028),
            ocrBox("let message = \"Hello, \\(name)\"", x: 0.12, top: 0.176, width: 0.48, height: 0.028),
            ocrBox("return message", x: 0.12, top: 0.214, width: 0.24, height: 0.028),
            ocrBox("}", x: 0.08, top: 0.252, width: 0.03, height: 0.028),
        ]

        let expected = """
        import Foundation
        func greet(name: String) -> String {
          let message = "Hello, \\(name)"
          return message
        }
        """
        #expect(OCRTextLayout.reconstruct(from: lines) == expected)
    }

    @Test("Falls back cleanly when bounds are degenerate")
    func zeroBoundsFallback() {
        let lines = [
            OCRLine(text: "First line", normalizedBounds: .zero, confidence: 0.9),
            OCRLine(text: "   ", normalizedBounds: .zero, confidence: 0.5),
            OCRLine(text: "Second line", normalizedBounds: .zero, confidence: 0.9),
        ]
        #expect(OCRTextLayout.reconstruct(from: lines) == "First line\nSecond line")
    }
    @Test func originalKeepsLineBreaksAndSmartKeepsTechnicalCharacters() {
        func pair(_ first: String, _ second: String) -> OCRTextLayout.Output {
            OCRTextLayout.prepare([
                ocrBox(first, x: 0.05, top: 0.10, width: 0.85, height: 0.03),
                ocrBox(second, x: 0.05, top: 0.14, width: 0.3, height: 0.03)
            ])
        }
        let url = pair("https://example.org/my-file-", "release.zip")
        #expect(url.original == "https://example.org/my-file-\nrelease.zip")
        #expect(url.smart == "https://example.org/my-file-release.zip")
        #expect(pair("See https://example.org", "for details.").smart == "See https://example.org for details.")
        #expect(pair("Contact alice@example.com", "for help.").smart == "Contact alice@example.com for help.")
        #expect(pair("We use state-of-the-", "art tools.").smart == "We use state-of-the-art tools.")
        #expect(pair("The final total is", "3.14 dollars.").smart == "The final total is 3.14 dollars.")
        let email = [ocrBox("alice", x: 0.1, top: 0.1, width: 0.1, height: 0.03),
                     ocrBox("@example.com", x: 0.201, top: 0.1, width: 0.24, height: 0.03)]
        #expect(OCRTextLayout.reconstruct(from: email) == "alice@example.com")
    }

    @Test func fieldsTableAndLongValuesStayInRows() {
        let fields = ["项目名称：Luma 截图工具", "项目版本：2026 年测试版", "系统环境：macOS 26.1"]
        let boxes = fields.enumerated().map {
            ocrBox($1, x: 0.05, top: Double($0) * 0.05, width: 0.5, height: 0.03)
        }
        #expect(OCRTextLayout.reconstruct(from: boxes) == fields.joined(separator: "\n"))
        let rows = [["Name", "Count", "Price"], ["Apple", "12", "25.00"], ["Pear", "32", "16.00"]]
        var table: [OCRLine] = []
        for (y, row) in rows.enumerated() {
            for (x, value) in row.enumerated() {
                table.append(ocrBox(value, x: 0.04 + Double(x) * 0.33, top: Double(y) * 0.05,
                                    width: 0.07, height: 0.03))
            }
        }
        let result = OCRTextLayout.prepare(table.reversed())
        #expect(result.smart == "Name  Count  Price\nApple  12  25.00\nPear  32  16.00")
        #expect(result.original == "Name\tCount\tPrice\nApple\t12\t25.00\nPear\t32\t16.00")
        let pairs = [
            ocrBox("Project", x: 0.03, top: 0.1, width: 0.10, height: 0.03),
            ocrBox("This is a native screenshot application", x: 0.30, top: 0.1, width: 0.60, height: 0.03),
            ocrBox("Status", x: 0.03, top: 0.15, width: 0.10, height: 0.03),
            ocrBox("The final version passed all checks", x: 0.30, top: 0.15, width: 0.60, height: 0.03)
        ]
        #expect(OCRTextLayout.reconstruct(from: pairs) ==
                "Project  This is a native screenshot application\nStatus  The final version passed all checks")
    }

    @Test func pythonIndentationFollowsMonospaceColumns() {
        let source = ["def total(values):", "    for value in values:", "        print(value)", "    return len(values)"]
        let boxes = source.enumerated().map { index, line in
            let indent = line.prefix(while: { $0 == " " }).count
            return ocrBox(String(line.dropFirst(indent)), x: 0.04 + Double(indent) * 0.02,
                          top: 0.04 * Double(index), width: Double(line.count - indent) * 0.02, height: 0.03)
        }
        #expect(OCRTextLayout.reconstruct(from: boxes) == source.joined(separator: "\n"))
    }
}
