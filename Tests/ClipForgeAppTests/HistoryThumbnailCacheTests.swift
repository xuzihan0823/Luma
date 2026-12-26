import ClipForgeCore
import Foundation
import ImageIO
import Testing
@testable import ClipForgeApp

struct HistoryThumbnailCacheTests {
    private let fm = FileManager.default

    private func fixture(width: Int, height: Int) throws -> (URL, CaptureAsset) {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("external.png")
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(ctx.makeImage()), nil)
        try #require(CGImageDestinationFinalize(writer))
        return (root, CaptureAsset(mode: .longCapture, pixelWidth: width, pixelHeight: height, scale: 2, fileURL: url))
    }

    @Test(arguments: [[1200, 700], [320, 5000], [4800, 240], [4, 4]])
    func thumbnailLivesOnlyAsLongAsItsRevision(size: [Int]) async throws {
        let (root, input) = try fixture(width: size[0], height: size[1])
        defer { try? fm.removeItem(at: root) }
        let store = AssetStore(rootURL: root)
        let external = try #require(input.fileURL)
        let original = try Data(contentsOf: external)
        #expect(store.cachedThumbnailURL(for: input) == nil)
        let item = try await store.register(input)
        let cache = HistoryThumbnailCache()
        let file = try #require(store.cachedThumbnailURL(for: item))
        let first = try #require(await cache.image(for: item, store: store))
        #expect(max(first.width, first.height) <= 1024)
        #expect(first.width * first.height <= 30000)
        let stamp = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let hit = try #require(await cache.image(for: item, store: store))
        #expect(hit.width == first.width && hit.height == first.height)
        let hitStamp = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        #expect(stamp?.isEqual(hitStamp) == true)
        try Data([0]).write(to: file)
        _ = try #require(await cache.image(for: item, store: store))
        let valid = try Data(contentsOf: file)
        #expect(valid.count > 1)
        let newer = try await store.register(input)
        #expect(newer.fileURL != item.fileURL)
        #expect(!fm.fileExists(atPath: file.path))
        try await store.cacheThumbnail(valid, for: item)
        #expect(!fm.fileExists(atPath: file.path))
        _ = await cache.image(for: newer, store: store)
        let newFile = try #require(store.cachedThumbnailURL(for: newer))
        #expect(fm.fileExists(atPath: newFile.path))
        let deleted = try await store.prune(since: .distantPast, before: .distantFuture, keeping: [])
        #expect(deleted == [item.id])
        try await store.cacheThumbnail(valid, for: newer)
        #expect(!fm.fileExists(atPath: newFile.path))
        #expect(try Data(contentsOf: external) == original)
    }
}
