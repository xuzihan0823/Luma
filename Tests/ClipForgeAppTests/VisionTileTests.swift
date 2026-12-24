import AppKit
import ClipForgeCore
import Testing
import Vision
@testable import ClipForgeApp

@Test("Vision crops preserve full-image coordinates on both scrolling axes")
func visionTileGeometry() throws {
    #expect(VisionTile.layout(width: 1200, height: 1200).count == 1)
    for horizontal in [false, true] {
        let tiles = VisionTile.layout(width: horizontal ? 12000 : 1200, height: horizontal ? 1200 : 12000)
        #expect(tiles.count > 1)
        let first = try #require(tiles.first)
        let last = try #require(tiles.last)
        #expect(first.rect.origin == .zero)
        #expect(last.rect.maxX == last.size.width && last.rect.maxY == last.size.height)
        for (a, b) in zip(tiles, tiles.dropFirst()) {
            let seam = a.rect.intersection(b.rect)
            #expect(min(seam.width, seam.height) == 512)
            let field = CGRect(x: seam.midX - 80, y: seam.midY - 15, width: 160, height: 30)
            for tile in [a, b] {
                let fraction = NormalizedRect(field.offsetBy(dx: -tile.rect.minX, dy: -tile.rect.minY),
                                              in: tile.rect.size)
                let mapped = NormalizedRect(visionRect: tile.globalBounds(fraction.visionRect))
                let pixels = mapped.pixelRect(width: Int(tile.size.width), height: Int(tile.size.height))
                #expect(abs(pixels.minX - field.minX) < 0.001 && abs(pixels.minY - field.minY) < 0.001)
                #expect(abs(pixels.width - field.width) < 0.001 && abs(pixels.height - field.height) < 0.001)
            }
        }
    }
}

@Test("Overlap keeps one complete box, neighboring rows and single-sided detections")
func visionOverlap() {
    let field = CGRect(x: 0.1, y: 0.4, width: 0.3, height: 0.02)
    let fragment = CGRect(x: 0.1, y: 0.4, width: 0.1, height: 0.02)
    let other = field.offsetBy(dx: 0, dy: 0.03)
    let next = field.offsetBy(dx: 0, dy: -0.03)
    var results = VisionTileResults<CGRect>()
    results.append([fragment, other], bounds: { $0 })
    results.append([field, next], bounds: { $0 })
    #expect(results.values == [field, other, next])
}

@Test("Cancellation stops before the next Vision crop")
func cancelVisionTiles() throws {
    let context = try #require(CGContext(data: nil, width: 200, height: 12000, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    var processed = 0
    #expect(throws: CancellationError.self) {
        try VisionTile.scan(image, checkCancellation: {
            if processed == 1 { throw CancellationError() }
        }) { _, _ in processed += 1 }
    }
    #expect(processed == 1)
}

@Test("Real Vision reads all 100 rows and places redaction targets on their original lines",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_TEST"] == "1"))
@MainActor func longImageVision() async throws {
    let context = try #require(CGContext(data: nil, width: 1200, height: 12000, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor.white)
    context.fill(CGRect(x: 0, y: 0, width: 1200, height: 12000))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for row in 0..<100 {
        ("Luma project review 2026" as NSString).draw(at: NSPoint(x: 60, y: row * 120 + 40),
            withAttributes: [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    let image = try #require(context.makeImage())
    let lines = try await VisionOCRService().recognize(image: image)
    let targets = try await SmartRedactionDetector().detect(image: image)
    #expect(lines.count == 100 && targets.textLines.count == 100)
    #expect(Set(lines.map { Int((1 - $0.normalizedBounds.midY) * 100) }) == Set(0..<100))
    #expect(Set(targets.textLines.map { Int($0.bounds.center.y * 100) }) == Set(0..<100))
}

@Test("Retry crops in an offset tile keep full-image Vision coordinates")
func retryTileCoordinates() throws {
    for size in [CGSize(width: 3200, height: 1200), CGSize(width: 1200, height: 3200)] {
        let tile = try #require(VisionTile.layout(width: Int(size.width), height: Int(size.height)).last)
        let parts = tile.strips(count: 2)
        #expect(parts.count == 2)
        #expect(parts[0].rect.union(parts[1].rect) == tile.rect)
        let overlap = parts[0].rect.intersection(parts[1].rect)
        let field = CGRect(x: overlap.midX, y: overlap.midY, width: 100, height: 28)
        for part in parts {
            let local = NormalizedRect(field.offsetBy(dx: -part.rect.minX, dy: -part.rect.minY), in: part.rect.size)
            let mapped = NormalizedRect(visionRect: part.globalBounds(local.visionRect))
            let rect = mapped.pixelRect(width: Int(size.width), height: Int(size.height))
            #expect(abs(rect.minX - field.minX) < 0.001)
            #expect(abs(rect.minY - field.minY) < 0.001)
        }
    }
}

@Test("Dense text with wide margins is recovered and an all-white image stays empty",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_TEST"] == "1"))
@MainActor func denseMarginVision() async throws {
    let context = try #require(CGContext(data: nil, width: 2400, height: 1800, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor.white)
    context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1800))
    let service = VisionOCRService()
    let blank = try #require(context.makeImage())
    #expect(try await service.recognize(image: blank).isEmpty)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for i in 0..<48 {
        let text = i.isMultiple(of: 2)
            ? "第 \(i + 1) 行  文本识别与排版测试，Luma 可以提取图片中的中英文内容。"
            : "Row \(i + 1)   The morning light falls across the library and the garden."
        (text as NSString).draw(at: NSPoint(x: 38, y: 1800 - (i + 1) * 1800 / 48 + 3),
            withAttributes: [.font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    let lines = try await service.recognize(image: #require(context.makeImage()))
    #expect(Set(lines.map { Int((1 - $0.normalizedBounds.midY) * 48) }) == Set(0..<48))
    #expect(lines.allSatisfy { $0.normalizedBounds.maxX < 0.5 })
}

@Test func startupRecognitionKeepsAccurateChineseAndReturnsToAutomaticLanguageDetection() {
    let interim = VisionOCRService.makeTextRequest(startup: true)
    #expect(interim.revision == VNRecognizeTextRequestRevision2)
    #expect(interim.recognitionLevel == .accurate)
    #expect(interim.recognitionLanguages.contains("zh-Hans"))
    #expect(interim.recognitionLanguages.contains("en-US"))
    let normal = VisionOCRService.makeTextRequest(startup: false)
    #expect(normal.automaticallyDetectsLanguage)
    #expect(normal.recognitionLevel == .accurate)
}

@Test("Finishing warm-up before the first capture still protects the first user request")
func firstCaptureAfterOCRWarmUp() {
    var state = OCRModelPreparation()
    let worker = Process()
    #expect(state.begin(worker) == true)
    #expect(state.begin(Process()) == false)
    state.finish(worker, succeeded: true)
    #expect(state.useStartupModel)
    state.didRecognizeText()
    #expect(!state.useStartupModel)
}

@Test("A slow, failed or obsolete worker cannot promote the normal OCR model")
func slowOrFailedOCRWarmUp() {
    var state = OCRModelPreparation()
    let first = Process()
    #expect(state.begin(first) == true)
    #expect(state.useStartupModel)
    state.didRecognizeText()
    #expect(state.useStartupModel)
    state.finish(first, succeeded: false)
    #expect(state.useStartupModel)
    #expect(state.needsRetry)
    let next = Process()
    #expect(state.begin(next) == true)
    state.finish(first, succeeded: true)
    #expect(state.worker === next)
    #expect(state.useStartupModel)
    state.finish(next, succeeded: true)
    #expect(!state.useStartupModel)
}

@Test("OCR preparation retries once and ignores completion after shutdown")
func boundedOCRPreparation() {
    var state = OCRModelPreparation()
    for _ in 0..<2 {
        let worker = Process()
        #expect(state.begin(worker) == true)
        state.finish(worker, succeeded: false)
    }
    #expect(!state.needsRetry)
    #expect(state.useStartupModel)
    #expect(state.begin(Process()) == false)

    var stopping = OCRModelPreparation()
    let worker = Process()
    #expect(stopping.begin(worker) == true)
    stopping.didRecognizeText()
    let stopped = stopping.stop()
    #expect(stopped === worker)
    stopping.finish(worker, succeeded: true)
    #expect(stopping.useStartupModel)
    #expect(!stopping.needsRetry)
    #expect(stopping.begin(Process()) == false)
}

@Test("The isolated OCR probe actually reads the synthetic text",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_VISION_TEST"] == "1"))
func verifyOCRPreparation() throws {
    try VisionOCRService.prepareModels()
}
