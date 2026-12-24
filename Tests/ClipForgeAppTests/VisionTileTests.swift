import AppKit
import ClipForgeCore
import Testing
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
