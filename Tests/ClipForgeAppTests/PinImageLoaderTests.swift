import AppKit
import ClipForgeCore
import ImageIO
import Testing
@testable import ClipForgeApp

struct PinImageLoaderTests {
    private func fixture() throws -> CaptureAsset {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        let context = try #require(CGContext(data: nil, width: 128, height: 10000, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 10000))
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(writer))
        return CaptureAsset(mode: .longCapture, pixelWidth: 128, pixelHeight: 10000, scale: 2, fileURL: url)
    }

    @Test func pinResolutionAndSharedLifetime() async throws {
        let asset = try fixture()
        let file = try #require(asset.fileURL)
        defer { try? FileManager.default.removeItem(at: file) }
        let loader = PinImageLoader()
        let small = try #require(PinImageLoader.Request(asset: asset, size: .init(width: 10, height: 750), scale: 2))
        let zoom = try #require(PinImageLoader.Request(asset: asset, size: .init(width: 20, height: 1500), scale: 2))
        let first = try #require(await loader.load(small))
        #expect(first.height <= 1536)
        let second = try #require(await loader.load(small))
        #expect(first === second)
        let enlarged = try #require(await loader.load(zoom))
        #expect(enlarged.height > first.height && enlarged.height <= 3072)
        #expect(PinImageLoader.Request.limit(width: 8000, height: 8000, desired: 6000) == 2000)
        #expect(PinImageLoader.Request.limit(width: 440, height: 200, desired: 1000) == 440)
        #expect(PinImageLoader.Request(asset: asset, size: .zero, scale: 2) == nil)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await loader.load(zoom)
        }
        #expect(await cancelled.value == nil)
    }

    @Test @MainActor func pinClosedBeforeDecodeCannotReopen() async throws {
        _ = NSApplication.shared
        let asset = try fixture()
        let file = try #require(asset.fileURL)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = PinWindowManager(resultActions: ResultActions())
        manager.show(asset: asset)
        #expect(manager.activeAssetIDs == [asset.id])
        manager.close(assetID: asset.id)
        #expect(manager.activeAssetIDs.isEmpty)
        await Task.yield()
        #expect(manager.activeAssetIDs.isEmpty)
    }
}
