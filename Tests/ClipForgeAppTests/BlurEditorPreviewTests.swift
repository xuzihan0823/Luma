import AppKit
import ClipForgeCore
import ImageIO
import Testing
@testable import ClipForgeApp

struct BlurEditorPreviewTests {
    private let size = CGSize(width: 1000, height: 3200)
    private let viewport = CGRect(x: 200, y: 2100, width: 600, height: 600)

    private func white(_ width: Int, _ height: Int) throws -> CGContext {
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        let image = try #require(try white(Int(size.width), Int(size.height)).makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        return url
    }

    private func red(_ image: CGImage, _ x: Double, _ y: Double) throws -> UInt8 {
        let area = CGRect(x: floor(x * Double(image.width)), y: floor(y * Double(image.height)), width: 1, height: 1)
        let sample = try #require(image.cropping(to: area))
        let ctx = try white(1, 1)
        ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try #require(ctx.data).load(as: UInt8.self)
    }

    @Test func detailIsBoundedAndUsesTopLeftPixels() throws {
        let image = CGRect(origin: .zero, size: size)
        let region = try #require(BlurPreviewRegion(imageRect: image, viewport: viewport, backingScale: 2, source: size))
        #expect(region.maxEdge == 3200)
        #expect(region.bounds.center.y == 0.25)
        #expect(region.bounds.center.x == 0.5)
        #expect(BlurPreviewRegion(imageRect: image, viewport: viewport, backingScale: 2,
                                  source: CGSize(width: 100, height: 320)) == nil)
        let huge = try #require(BlurPreviewRegion(imageRect: image, viewport: viewport, backingScale: 2,
                                                  source: CGSize(width: 8000, height: 8000)))
        #expect(huge.maxEdge == 2000)
        let long = try #require(BlurPreviewRegion(imageRect: image, viewport: viewport, backingScale: 4,
                                                  source: CGSize(width: 200, height: 100_000)))
        #expect(long.maxEdge <= 8192)
    }

    @Test func pendingMasksProtectRectanglesDotsAndStrokes() throws {
        let ctx = try white(200, 200)
        let items: [RedactionItem] = [
            .init(geometry: .rect(.init(x: 0.1, y: 0.1, width: 0.2, height: 0.2))),
            .init(geometry: .stroke(points: [.init(x: 0.6, y: 0.2)], normalizedWidth: 0.1)),
            .init(geometry: .stroke(points: [.init(x: 0.2, y: 0.6), .init(x: 0.8, y: 0.6)], normalizedWidth: 0.1))
        ]
        BlurPendingMask.draw(items, in: CGRect(x: 0, y: 0, width: 200, height: 200), context: ctx)
        let image = try #require(ctx.makeImage())
        #expect(try red(image, 0.2, 0.2) == 0)
        #expect(try red(image, 0.6, 0.2) == 0)
        #expect(try red(image, 0.5, 0.6) == 0)
        #expect(try red(image, 0.2, 0.8) == 255)
    }

    @Test @MainActor func rapidEditsAndViewportChangesOnlyPublishCurrentMaskedPixels() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = BlurEditorViewModel()
        model.load(url: url) { Issue.record("Unexpected preview load failure") }
        #expect(model.isLoadingPreview && model.originalPreviewImage == nil)
        await model.previewTask?.value
        let base = try #require(model.originalPreviewImage)
        #expect(base.height <= BlurPreviewDecoder.baseEdge)
        model.styleKind = .solid
        model.solidFill = .black
        model.brushWidth = 0.05
        model.addManualRect(.init(x: 0.4, y: 0.23, width: 0.2, height: 0.04))
        let first = try #require(model.previewTask)
        model.addBrushStroke([.init(x: 0.1, y: 0.2), .init(x: 0.9, y: 0.2)])
        #expect(first.isCancelled)
        #expect(model.isRenderingPreview && model.renderedPreviewImage == nil)
        await model.previewTask?.value
        let output = try #require(model.renderedPreviewImage)
        #expect(try red(output, 0.5, 0.25) < 40)
        #expect(try red(output, 0.5, 0.2) < 40)
        let image = CGRect(origin: .zero, size: size)
        model.requestDetail(imageRect: image, viewport: viewport.offsetBy(dx: 0, dy: -1500), backingScale: 2)
        let stale = try #require(model.detailTask)
        model.requestDetail(imageRect: image, viewport: viewport, backingScale: 2)
        #expect(stale.isCancelled)
        await model.detailTask?.value
        let detail = try #require(model.detail)
        #expect(detail.image.width < 700 && detail.image.height < 700)
        #expect(detail.bounds.center.y == 0.25)
        #expect(try red(detail.image, 0.5, 0.5) < 40)
        #expect(try red(detail.image, 0.5, 0.25) < 40)
        #expect(try red(detail.image, 0.5, 0.8) > 240)
        let asset = CaptureAsset(mode: .longCapture, pixelWidth: 1000, pixelHeight: 3200, scale: 1, fileURL: url)
        try await RedactionRenderer.withExportedAsset(asset, document: model.document) { rendered in
            let file = try #require(rendered.fileURL)
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let full = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(full.width == 1000 && full.height == 3200)
            #expect(try red(full, 0.5, 0.25) < 40)
            #expect(try red(full, 0.5, 0.2) < 40)
        }
        model.undo()
        #expect(model.detail == nil)
        model.clearAll()
        #expect(model.renderedPreviewImage === model.originalPreviewImage)
        #expect(model.previewTask == nil)
        model.releasePreview()
    }

    @Test @MainActor func invalidMaskAndWindowClosureFailClosed() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = BlurEditorViewModel()
        model.load(url: url) { Issue.record("Unexpected preview load failure") }
        let stale = try #require(model.previewTask)
        model.load(url: url) { Issue.record("Unexpected preview load failure") }
        #expect(stale.isCancelled)
        await model.previewTask?.value
        model.addManualRect(.init(x: 0.1, y: 0.1, width: 0, height: 0.1))
        await model.previewTask?.value
        #expect(model.renderedPreviewImage == nil && !model.isRenderingPreview)
        model.undo()
        #expect(model.renderedPreviewImage != nil)
        model.requestDetail(imageRect: CGRect(origin: .zero, size: size), viewport: viewport, backingScale: 2)
        let detail = try #require(model.detailTask)
        model.releasePreview()
        await detail.value
        #expect(detail.isCancelled)
        #expect(model.detail == nil && model.originalPreviewImage == nil && model.renderedPreviewImage == nil)
    }
}
