import AppKit
import LumaCore
import Testing
@testable import LumaApp

@Test func spacingConsidersOnlyUnseparatedMixedText() {
    func marked(_ text: String) -> String {
        let points = Set(OCRSpacing.candidates(in: text))
        return text.indices.map { (points.contains($0) ? "|" : "") + String(text[$0]) }.joined()
    }
    #expect(marked("版本：2026年测试版") == "版本：2026|年测试版")
    #expect(marked("说明：支持PDF导出") == "说明：支持|PDF|导出")
    #expect(marked("环境：macOS26.1") == "环境：macOS|26.1")
    for text in ["环境：macOS 26.1", "设备：iPhone15Pro", "下载：https://example.org/中文12",
                 "邮箱：中文2@example.com", "文件：中文2026.png", "版本：v2.10.3", "代码：print(值1)",
                 "键名：中文2_id", "订单号：A123B456", "版本：2026 年测试版", "Hello world"] {
        #expect(marked(text) == text)
    }
}

@Test func oneSidedGlyphBearingsDoNotSplitEmbeddedWords() {
    for (input, spaced) in [("请在11月提交", "请在 11 月提交"), ("适用于Mac电脑", "适用于 Mac 电脑")] {
        let edges = OCRSpacing.candidates(in: input)
        #expect(edges.count == 2)
        for edge in edges {
            #expect(OCRSpacing.inserting([edge], at: edges, in: input) == input)
        }
        #expect(OCRSpacing.inserting(Set(edges), at: edges, in: input) == spaced)
    }
}

@Test func spacingUsesInkAndLocalScaleOnLightAndDarkBackgrounds() throws {
    for scale in [1, 2] {
        for dark in [true, false] {
            let context = try #require(CGContext(data: nil, width: 108 * scale, height: 34 * scale,
                                                 bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(gray: dark ? 0.1 : 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 108, height: 34))
            let blank = try #require(context.makeImage())
            #expect(OCRSpacing.InkProfile(blank) == nil)
            context.setFillColor(gray: dark ? 1 : 0, alpha: 1)
            // The same line has tight 3 px tracking, a 7 px natural gap and a 10 px space.
            for x in [2, 15, 28, 45, 65, 78, 91] {
                context.fill(CGRect(x: x, y: 3, width: 10, height: 28))
                context.setFillColor(gray: dark ? 0.1 : 1, alpha: 1)
                context.fill(CGRect(x: x + 2, y: 6, width: 6, height: 22))
                context.setFillColor(gray: dark ? 1 : 0, alpha: 1)
            }
            let line = try #require(context.makeImage())
            let profile = try #require(OCRSpacing.InkProfile(line))
            #expect(profile.hasSpace(at: 60 * scale))
            #expect(!profile.hasSpace(at: 42 * scale))
            #expect(!profile.hasSpace(at: 14 * scale))
            #expect(!profile.hasSpace(at: 20 * scale))
            #expect(!profile.hasSpace(at: 107 * scale))
            #expect(!profile.hasSpace(at: -1))
        }
    }
}

@Test("Vision preserves paired spaced and unspaced Chinese fields",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_TEST"] == "1"))
@MainActor func mixedTextSpacingVision() async throws {
    let fields = ["项目版本：2026 年测试版", "项目版本：2026年测试版",
                  "系统环境：macOS 26.1", "系统环境：macOS26.1"]
    let context = try #require(CGContext(data: nil, width: 800, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor.white)
    context.fill(CGRect(x: 0, y: 0, width: 800, height: 300))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for (index, field) in fields.enumerated() {
        (field as NSString).draw(at: NSPoint(x: 50, y: 227 - 52 * index),
                                 withAttributes: [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    let lines = try await VisionOCRService().recognize(image: #require(context.makeImage()))
    let ordered = lines.sorted { $0.normalizedBounds.midY > $1.normalizedBounds.midY }
    #expect(ordered.map(\.text) == fields)
    #expect(OCRTextLayout.prepare(lines).original == ordered.map(\.originalText).joined(separator: "\n"))
}

@Test("Odd-width glyph masks keep the 72-level contrast boundary on both light and dark backgrounds")
func exactInkContrast() throws {
    for (background, faint, ink) in [(4, 75, 76), (252, 181, 180)] {
        let ctx = try #require(CGContext(data: nil, width: 65, height: 15, bitsPerComponent: 8,
                                         bytesPerRow: 65, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<15 {
            for x in 0..<65 {
                let stroke = (2...6).contains(x) || (10...14).contains(x) || (30...34).contains(x) || x >= 61
                bytes[y * 65 + x] = UInt8(stroke ? ink : (x == 22 ? faint : background))
            }
        }
        let image = try #require(ctx.makeImage())
        let profile = try #require(OCRSpacing.InkProfile(image))
        #expect(profile.hasSpace(at: 22))
        #expect(profile.hasSpace(at: 50))
        #expect(!profile.hasSpace(at: 8))
    }
}
