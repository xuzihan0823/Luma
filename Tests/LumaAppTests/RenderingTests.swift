import AppKit
import LumaCore
import ImageIO
import Testing
@testable import LumaApp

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

@Test("Tall narrow previews cover both ends of the full image", arguments: [80_000, 81_000, 200_000])
func tallPreview(height: Int) async throws {
    let ctx = try canvas(8, height)
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: height - 1000, width: 8, height: 1000))
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 1000))
    let update = try await LongCaptureProcessor().begin(image: #require(ctx.makeImage()), scale: 1)
    let result = try #require(update.preview)
    #expect(result.height <= 8192)
    #expect(try pixel(result, x: 0, y: 0)[0] > 240)
    #expect(try pixel(result, x: 0, y: result.height - 1)[2] > 240)
}

@Test("Long capture checks the height limit before importing a seed")
func longCaptureBudget() async throws {
    let image = try #require(try canvas(8, LongCaptureLimits.maxOutputHeight + 1).makeImage())
    await #expect(throws: CaptureError.self) {
        try await LongCaptureProcessor().begin(image: image, scale: 1)
    }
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

private func scrollingFrame(_ offset: Int, horizontal: Bool = false, length: Int = 320, tooltip: Bool = false) throws -> CGImage {
    let ctx = try canvas(horizontal ? length : 128, horizontal ? 128 : length)
    let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
    for y in 0..<ctx.height {
        for x in 0..<ctx.width {
            let row = UInt32(offset + (horizontal ? x : y))
            let column = UInt32(horizontal ? y : x)
            let a = row &* 2_654_435_761
            let color = ((a << 7) | (a >> 25)) ^ (column &* 2_246_822_519)
            let i = y * ctx.bytesPerRow + x * 4
            bytes[i] = UInt8(truncatingIfNeeded: color)
            bytes[i + 1] = UInt8(truncatingIfNeeded: color >> 8)
            bytes[i + 2] = UInt8(truncatingIfNeeded: color >> 16)
            bytes[i + 3] = 255
        }
    }
    if tooltip {
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 8, y: 2, width: 60, height: 8))
    }
    return try #require(ctx.makeImage())
}

@Test("An old preview and the final image keep independent pixels after the session closes")
func detachedStitchImages() async throws {
    func images() async throws -> (CGImage, CGImage) {
        let processor = LongCaptureProcessor()
        var update = try await processor.begin(image: scrollingFrame(0), scale: 1)
        let first = try #require(update.preview)
        for offset in stride(from: 60, through: 2400, by: 60) {
            update = try await processor.sample(scrollingFrame(offset), previous: update.canvas)
        }
        return (first, try await processor.finish(update.canvas))
    }
    let (preview, final) = try await images()
    let original = try scrollingFrame(0)
    let expected = try scrollingFrame(0, length: 2720)
    #expect(final.height == expected.height)
    #expect(try #require(preview.dataProvider?.data as Data?) == original.dataProvider?.data as Data?)
    #expect(try #require(final.dataProvider?.data as Data?) == expected.dataProvider?.data as Data?)
}

@Test("Rust stitcher preserves RGBA, scale and viewport on either axis", arguments: [false, true])
func nativeStitchAxis(horizontal: Bool) async throws {
    let processor = LongCaptureProcessor()
    var update = try await processor.begin(image: scrollingFrame(100, horizontal: horizontal), scale: 2, horizontal: horizontal)
    for offset in [160, 120, 60, 120, 200] {
        update = try await processor.sample(scrollingFrame(offset, horizontal: horizontal), previous: update.canvas)
        #expect(update.motion == .moved)
    }
    #expect(update.canvas.length == 460)
    #expect(update.canvas.scale == 2)
    #expect(update.canvas.viewport.end == 1)
    let actual = try await processor.finish(update.canvas)
    let expected = try scrollingFrame(60, horizontal: horizontal, length: 460)
    #expect(actual.width == expected.width && actual.height == expected.height)
    #expect((actual.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?))
}

@Test("Pause and completion discard uncommitted appends and prepends, reset keeps a separate session")
func stagedFrameRollback() async throws {
    let processor = LongCaptureProcessor()
    let image = try scrollingFrame(100)
    let seed = try await processor.begin(image: image, scale: 2)
    let discarded = try await processor.sample(scrollingFrame(160), previous: seed.canvas)
    #expect(discarded.canvas.height == 380)
    let resumed = try await processor.sample(scrollingFrame(60), previous: seed.canvas)
    #expect(resumed.canvas.height == 360)
    let reset = try await processor.begin(image: scrollingFrame(400), scale: 1)
    let saved = try await processor.finish(seed.canvas)
    #expect((saved.dataProvider?.data as Data?) == (image.dataProvider?.data as Data?))
    await #expect(throws: CaptureError.self) { try await processor.finish(resumed.canvas) }
    let fresh = try await processor.finish(reset.canvas)
    let expected = try scrollingFrame(400)
    #expect((fresh.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?))
}

@Test("Invalid frames and cancelled samples keep the accepted image available")
func interruptedStitch() async throws {
    let processor = LongCaptureProcessor()
    let seed = try await processor.begin(image: scrollingFrame(100), scale: 1)
    await #expect(throws: CaptureError.self) {
        try await processor.sample(scrollingFrame(150, length: 321), previous: seed.canvas)
    }
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await processor.sample(scrollingFrame(150), previous: seed.canvas)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let output = try await processor.finish(seed.canvas)
    #expect(output.height == 320)
}

@Test("A changing tooltip cannot prevent exporting a confirmed three-pixel tail")
func confirmedScrollTail() async throws {
    let processor = LongCaptureProcessor()
    let seed = try await processor.begin(image: scrollingFrame(100), scale: 1)
    let body = try await processor.sample(scrollingFrame(160), previous: seed.canvas)
    let first = try await processor.sample(scrollingFrame(163, tooltip: true), previous: body.canvas)
    let second = try await processor.sample(scrollingFrame(163), previous: first.canvas)
    let result = try await processor.finish(second.canvas)
    #expect(result.height == 383)
    let expected = try scrollingFrame(100, length: 383)
    #expect((result.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?))
}

@Test("Rust-backed output remains readable after releasing the canvas and retrying completion")
func verticalImageLifetime() async throws {
    func finish() async throws -> CGImage {
        let processor = LongCaptureProcessor()
        let seed = try await processor.begin(image: scrollingFrame(100), scale: 2)
        let update = try await processor.sample(scrollingFrame(40), previous: seed.canvas)
        let output = try await processor.finish(update.canvas)
        _ = try await processor.finish(update.canvas)
        return output
    }
    let output = try await finish()
    let expected = try scrollingFrame(40, length: 380)
    #expect(output.height == expected.height)
    #expect((output.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?))
}

@Test("Streamed PNG preserves straight alpha, top-down order, and the last partial strip")
func streamedRows() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    try StreamingPNG.write(to: url, width: 5, height: 2051, space: space) { strip, rows in
        strip.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        strip.fill(CGRect(x: 0, y: 0, width: 5, height: rows.count))
        strip.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        strip.fill(CGRect(x: 0, y: rows.count - 1, width: 5, height: 1))
    }
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == 5 && image.height == 2051)
    for y in [0, 1024, 2048] {
        #expect(try pixel(image, x: 4, y: y) == [0, 255, 0, 255])
    }
    for y in [1023, 2047, 2050] {
        let value = try pixel(image, x: 4, y: y)
        #expect(value[0] == value[3] && (127...128).contains(value[3]))
    }
}

@Test("A failed strip removes only the temporary PNG created by this operation")
func streamedCancellation() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    #expect(throws: CancellationError.self) {
        try StreamingPNG.write(to: url, width: 3, height: 4096, space: space) { _, rows in
            if rows.lowerBound > 0 { throw CancellationError() }
        }
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    let original = Data([1, 2, 3])
    try original.write(to: url)
    #expect(throws: RedactionRendererError.self) {
        try StreamingPNG.write(to: url, width: 3, height: 5, space: space) { _, _ in }
    }
    #expect(try Data(contentsOf: url) == original)
}

@Test("Streaming keeps brush masks across both horizontal tiles and vertical strips",
      arguments: [[128, 10241], [10241, 128]])
func streamedMaskSeams(size: [Int]) throws {
    let w = size[0], h = size[1]
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("base.png")
    let ctx = try canvas(w, h)
    ctx.setFillColor(CGColor.white)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let dst = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dst, try #require(ctx.makeImage()), nil)
    try #require(CGImageDestinationFinalize(dst))
    let vertical = w < h
    let points: [NormalizedPoint] = vertical ? [.init(x: 0.5, y: 0.15), .init(x: 0.5, y: 0.25)]
                                           : [.init(x: 0.15, y: 0.5), .init(x: 0.25, y: 0.5)]
    let item = RedactionItem(geometry: .stroke(points: points, normalizedWidth: 0.2), style: .solid(.black))
    let input = CaptureAsset(mode: .longCapture, pixelWidth: w, pixelHeight: h, scale: 1, fileURL: url)
    let output = try RedactionRenderer().render(asset: input, document: .init(items: [item]), outputDirectory: root)
    let file = try #require(output.fileURL)
    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    for n in 2047...2049 {
        let value = try pixel(image, x: vertical ? 64 : n, y: vertical ? n : 64)
        #expect(value[0] < 30 && value[3] == 255)
    }
    #expect(try pixel(image, x: w - 1, y: h - 1)[0] > 245)
}

@Test("Horizontal PNG streams odd strips from immutable column storage and preserves Display P3")
func horizontalStripExport() async throws {
    let width = 333, height = 1031
    let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            data[offset] = UInt8(x % 256)
            data[offset + 1] = UInt8(y % 256)
            data[offset + 2] = 31
            data[offset + 3] = 255
        }
    }
    let processor = LongCaptureProcessor()
    let seed = try await processor.begin(image: #require(ctx.makeImage()), scale: 2, horizontal: true)
    let result = try await processor.finishForExport(seed.canvas)
    let retry = try await processor.finishForExport(seed.canvas)
    #expect(result === retry)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
    defer { try? FileManager.default.removeItem(at: url) }
    try StreamingPNG.writeHorizontal(result, to: url)
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.colorSpace?.name == CGColorSpace.displayP3)
    let decoded = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    decoded.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let decodedBytes = try #require(decoded.data)
    #expect(memcmp(data, decodedBytes, width * height * 4) == 0)
}

@Test("Throttled previews catch up on a stationary frame and can flush when paused", arguments: [false, true])
func deferredPreview(horizontal: Bool) async throws {
    let processor = LongCaptureProcessor()
    var update = try await processor.begin(image: scrollingFrame(100, horizontal: horizontal), scale: 1, horizontal: horizontal)
    for offset in stride(from: 160, through: 820, by: 60) {
        update = try await processor.sample(scrollingFrame(offset, horizontal: horizontal), previous: update.canvas,
                                            previewRequested: offset != 820)
    }
    #expect(update.canvas.previewPending && update.preview == nil)
    let paused = try await processor.preview(update.canvas)
    let latest = try await processor.sample(scrollingFrame(820, horizontal: horizontal), previous: update.canvas)
    let image = try #require(latest.preview)
    #expect(!latest.canvas.previewPending)
    let final = try await processor.finish(latest.canvas)
    #expect((image.dataProvider?.data as Data?) == (final.dataProvider?.data as Data?))
    #expect((paused.dataProvider?.data as Data?) == (final.dataProvider?.data as Data?))
}

@Test("An unprofiled device RGB capture still exports without inventing an ICC profile")
func unprofiledLongPNG() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
    defer { try? FileManager.default.removeItem(at: url) }
    try StreamingPNG.write(to: url, width: 40, height: 5, space: CGColorSpaceCreateDeviceRGB()) { ctx, _ in
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 5))
    }
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(try pixel(image, x: 20, y: 2) == [255, 0, 0, 255])
}
