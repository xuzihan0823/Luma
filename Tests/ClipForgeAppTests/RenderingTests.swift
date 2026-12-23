import AppKit
import ClipForgeCore
import ImageIO
import Testing
@testable import ClipForgeApp

private func canvas(_ width: Int, _ height: Int) throws -> CGContext {
    try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
}

private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
    let target = try canvas(1, 1)
    let source = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
    target.draw(source, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let bytes = try #require(target.data).assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: bytes, count: 4))
}

@Test("Overlapping effects preserve earlier solid redactions in the exported PNG", arguments: [8192, 8193, 20_000])
@MainActor func redactedPNG(height: Int) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("source.png")
    let ctx = try canvas(256, height)
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 256, height: height))
    let image = try #require(ctx.makeImage())
    let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    try #require(CGImageDestinationFinalize(dest))
    let original = CaptureAsset(mode: .longCapture, pixelWidth: 256, pixelHeight: height, scale: 2, fileURL: url)
    let doc = RedactionDocument(items: [
        RedactionItem(geometry: .rect(.init(x: 0.1, y: 0.2, width: 0.8, height: 0.1)), style: .solid(.black)),
        RedactionItem(geometry: .rect(.init(x: 0.35, y: 0.23, width: 0.3, height: 0.04)), style: .gaussianBlur)
    ])
    let result = try RedactionRenderer.shared.render(asset: original, document: doc, outputDirectory: directory)
    let file = try #require(result.fileURL)
    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    let saved = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(try pixel(saved, x: 128, y: height / 4)[0] < 40)
    #expect(try pixel(saved, x: 128, y: 3 * height / 4)[0] > 240)
    #expect(try pixel(image, x: 128, y: height / 4)[0] > 240)
}

@Test("Brush and rectangle masks survive composition across adjacent export tiles")
@MainActor func redactionTileSeams() throws {
    let height = 10_240
    let ctx = try canvas(128, height)
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 128, height: height))
    let image = try #require(ctx.makeImage())
    let items = [
        RedactionItem(geometry: .stroke(points: [.init(x: 0.25, y: 0.18), .init(x: 0.25, y: 0.22)], normalizedWidth: 0.3), style: .solid(.black)),
        RedactionItem(geometry: .rect(.init(x: 0.6, y: 0.19, width: 0.3, height: 0.02)), style: .solid(.black)),
        RedactionItem(geometry: .rect(.init(x: 0.1, y: 0.195, width: 0.8, height: 0.01)), style: .pixelate, intensity: 0.1)
    ]
    let result = try RedactionRenderer.shared.render(image: image, items: items)
    // The app's black swatch is (0.08, 0.08, 0.09). Compare with the solid-only region above the tile seam.
    let swatch = try pixel(result, x: 32, y: 1990)
    #expect((19...21).contains(swatch[0]) && swatch[0] == swatch[1] && swatch[3] == 255)
    for row in [2047, 2048, 2049] {
        #expect(try pixel(result, x: 32, y: row) == swatch)
        #expect(try pixel(result, x: 96, y: row) == swatch)
        #expect(try pixel(result, x: 64, y: row)[0] > 245)
    }
}

@Test("Invalid items cannot silently disappear from a batch")
@MainActor func invalidRedactionFailsClosed() throws {
    let image = try #require(try canvas(100, 100).makeImage())
    let items = [
        RedactionItem(geometry: .rect(.init(x: 0.1, y: 0.1, width: 0.7, height: 0.7))),
        RedactionItem(geometry: .stroke(points: [], normalizedWidth: 0.01))
    ]
    let renderer = RedactionRenderer.shared
    #expect(throws: RedactionRendererError.self) { try renderer.render(image: image, items: items) }
    #expect(renderer.renderPreview(baseImage: image, items: items, logicalSize: .zero) == nil)
}

@Test("Temporary PNG is removed after copy, cancelled save or registration, never the original")
@MainActor func temporaryExportLifetime() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = directory.appendingPathComponent("original.png")
    let image = try #require(try canvas(120, 120).makeImage())
    let dest = try #require(CGImageDestinationCreateWithURL(original as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    try #require(CGImageDestinationFinalize(dest))
    let input = CaptureAsset(mode: .region, pixelWidth: 120, pixelHeight: 120, scale: 1, fileURL: original)
    let doc = RedactionDocument(items: [.init(geometry: .stroke(points: [.init(x: 0.4, y: 0.2)], normalizedWidth: 0.1), style: .solid(.white))])
    let store = AssetStore(rootURL: directory.appendingPathComponent("managed"))
    for step in 0...2 {
        var temporary: URL?
        do {
            try await RedactionRenderer.withExportedAsset(input, document: doc) { output in
                let url = try #require(output.fileURL)
                temporary = url
                #expect(!((try Data(contentsOf: url)).isEmpty))
                if step == 1 { throw CancellationError() }
                if step == 2 { _ = try await store.register(output) }
            }
        } catch is CancellationError { #expect(step == 1) }
        let path = try #require(temporary).path
        #expect(!FileManager.default.fileExists(atPath: path))
    }
    let assets = await store.allAssets()
    let managedURL = try #require(assets.first?.fileURL)
    #expect(FileManager.default.fileExists(atPath: managedURL.path))
    try await RedactionRenderer.withExportedAsset(input, document: .init()) { #expect($0 == input) }
    #expect(FileManager.default.fileExists(atPath: original.path))
}

@Test("A region shows the actual frozen pixels, only a live scrolling selection is transparent")
@MainActor func selectionPixels() throws {
    let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
    let selection = CGRect(x: 10, y: 60, width: 40, height: 30)
    let ctx = try canvas(100, 100)
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(bounds)
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 50, width: 100, height: 50))
    let frozen = try #require(ctx.makeImage())
    SelectionOverlayView.drawBackground(in: ctx, bounds: bounds, selection: selection, frozenImage: frozen)
    let result = try #require(ctx.makeImage())
    #expect(try pixel(result, x: 25, y: 20) == [255, 0, 0, 255])
    #expect(try (160...190).contains(Int(pixel(result, x: 70, y: 20)[0])))
    #expect(try (160...190).contains(Int(pixel(result, x: 25, y: 80)[2])))
    SelectionOverlayView.drawBackground(in: ctx, bounds: bounds, selection: selection, frozenImage: nil)
    let live = try #require(ctx.makeImage())
    #expect(try pixel(live, x: 25, y: 20)[3] == 0)
}

@Test("Tall narrow previews cover both ends of the full image", arguments: [80, 81, 200])
func tallPreview(sliceCount: Int) throws {
    let ctx = try canvas(64, 1000)
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 1000))
    let first = try #require(ctx.makeImage())
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 1000))
    let last = try #require(ctx.makeImage())
    let result = try LongCaptureImageProcessor.makePreview(slices: [first] + Array(repeating: last, count: sliceCount - 1))
    #expect(result.height <= 8192)
    #expect(try pixel(result, x: 0, y: 0)[0] > 240)
    #expect(try pixel(result, x: 0, y: result.height - 1)[2] > 240)
}

@Test("Long capture checks the memory budget before allocating a composite")
func longCaptureBudget() throws {
    let image = try #require(try canvas(3840, 100).makeImage())
    let count = LongCaptureLimits.heightLimit(width: image.width) / image.height + 1
    let slices = Array(repeating: image, count: count)
    #expect(throws: CaptureError.self) { try LongCaptureImageProcessor.stitch(slices: slices) }
}

@Test("Revisiting and extending both ends preserves every pixel including fixed header and footer")
func scrollingComposite() async throws {
    func frame(offset: Int, height: Int = 320) throws -> CGImage {
        let ctx = try canvas(64, height)
        let pixels = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<64 {
                let i = y * ctx.bytesPerRow + x * 4
                let row = offset + y
                let shade = y < 24 ? 0 : (y >= height - 36 ? 255 : (row * 71 + x * row * 13 + row / 4) % 256)
                for c in 0...2 { pixels[i + c] = UInt8(shade) }
                pixels[i + 3] = 255
            }
        }
        return try #require(ctx.makeImage())
    }
    let processor = LongCaptureProcessor()
    var update = try await processor.begin(image: frame(offset: 100), scale: 2)
    for offset in [160, 120, 60, 120, 200] {
        update = try await processor.sample(frame(offset: offset), previous: update.canvas)
        #expect(update.motion != .noMatch)
    }
    let actual = try await processor.finish(update.canvas)
    let expected = try frame(offset: 60, height: 460)
    try #require(actual.height == expected.height)
    let actualData = try #require(actual.dataProvider?.data as Data?)
    let expectedData = try #require(expected.dataProvider?.data as Data?)
    #expect(actualData.elementsEqual(expectedData))
}
