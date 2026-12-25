import Foundation
import Testing
@testable import ClipForgeCore

private struct SampleCapture: CaptureProvider {
    let file: URL
    var id = UUID()

    func capture(mode: CaptureMode) throws -> CaptureAsset {
        if mode == .region { throw CaptureError.cancelled }
        if mode == .window { throw CaptureError.unavailable("test failure") }
        return CaptureAsset(id: id, mode: mode, pixelWidth: 1, pixelHeight: 1, scale: 1, fileURL: file)
    }
}

private func fixtureDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

@Test("Failed asset transactions never delete an earlier revision or their input")
func storeRollback() async throws {
    let fm = FileManager.default
    let root = try fixtureDirectory()
    defer { try? fm.removeItem(at: root) }
    let input = root.appendingPathComponent("source.png")
    let replacement = root.appendingPathComponent("replacement.png")
    try Data([1]).write(to: input)
    try Data([2]).write(to: replacement)
    let store = AssetStore(rootURL: root)
    let original = try await store.register(SampleCapture(file: input).capture(mode: .display))
    let originalFile = try #require(original.fileURL)
    let index = root.appendingPathComponent("assets.json")
    try fm.moveItem(at: index, to: root.appendingPathComponent("backup.json"))
    try fm.createDirectory(at: index, withIntermediateDirectories: false)
    let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
    #expect(try await store.register(original) == original)
    let update = CaptureAsset(id: original.id, mode: .window, pixelWidth: 2, pixelHeight: 2, scale: 1, fileURL: replacement)
    await #expect(throws: (any Error).self) { try await store.register(update) }
    await #expect(throws: (any Error).self) { try await store.remove(original.id) }
    await #expect(throws: (any Error).self) { try await store.prune(since: .distantPast, before: .distantFuture, keeping: []) }
    #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == before)
    #expect(try Data(contentsOf: originalFile) == Data([1]))
    #expect(try Data(contentsOf: replacement) == Data([2]))
    #expect(await store.asset(for: original.id) == original)
}

@Test("A missing thumbnail rolls back the staged image without damaging the previous revision")
func thumbnailRollback() async throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("source.png")
    try Data([1]).write(to: file)
    let store = AssetStore(rootURL: root)
    let old = try await store.register(SampleCapture(file: file).capture(mode: .display))
    let invalid = CaptureAsset(id: old.id, mode: .display, pixelWidth: 1, pixelHeight: 1, scale: 1,
                               fileURL: file, thumbnailURL: root.appendingPathComponent("missing.png"))
    await #expect(throws: AssetStoreError.self) { try await store.register(invalid) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 3)
    #expect(await AssetStore(rootURL: root).recentAssets(limit: 1) == [old])
}

@Test("A cancelled or failed capture keeps the most recent image across restart")
@MainActor func restoreLastCapture() async throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let staging = AssetStore.stagingURL(in: root, for: id)
    try Data([1]).write(to: staging)
    let provider = SampleCapture(file: staging, id: id)
    let coordinator = CaptureCoordinator(provider: provider, assetStore: AssetStore(rootURL: root))
    let first = try #require(await coordinator.start(.display))
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    #expect(await coordinator.start(.region) == nil)
    #expect(await coordinator.start(.window) == nil)
    #expect(coordinator.latestAsset == first)
    let restored = CaptureCoordinator(provider: provider, assetStore: AssetStore(rootURL: root))
    await restored.restoreLatest()
    #expect(restored.latestAsset == first)
}

@Test("A damaged index survives registration and pruning, only this capture's staging file is discarded")
func unreadableIndex() async throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let index = root.appendingPathComponent("assets.json")
    let original = Data("[{".utf8)
    try original.write(to: index)
    let store = AssetStore(rootURL: root)
    let id = UUID()
    let staging = AssetStore.stagingURL(in: root, for: id)
    try Data([1]).write(to: staging)
    let other = try SampleCapture(file: staging).capture(mode: .display)
    await #expect(throws: AssetStoreError.self) { try await store.registerCapture(other) }
    #expect(try Data(contentsOf: staging) == Data([1]))
    let owned = try SampleCapture(file: staging, id: id).capture(mode: .display)
    await #expect(throws: AssetStoreError.self) { try await store.registerCapture(owned) }
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    await #expect(throws: AssetStoreError.self) { try await store.prune(since: .distantPast, before: .distantFuture, keeping: []) }
    await #expect(throws: AssetStoreError.self) { try await store.remove([id], keeping: []) }
    #expect(try Data(contentsOf: index) == original)
}

@Test("Retention preserves older installations, open windows and independent copies")
func storeRetention() async throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AssetStore(rootURL: root)
    let original = root.appendingPathComponent("export.png")
    try Data([1]).write(to: original)
    var images: [CaptureAsset] = []
    for time in 0...3 {
        images.append(try await store.register(.init(createdAt: Date(timeIntervalSince1970: Double(time)),
            mode: .display, pixelWidth: 1, pixelHeight: 1, scale: 1, fileURL: original)))
    }
    let removed = try await store.prune(since: images[1].createdAt, before: images[3].createdAt, keeping: [images[2].id])
    #expect(removed == [images[1].id])
    #expect(await AssetStore(rootURL: root).recentAssets(limit: 10) == [images[3], images[2], images[0]])
    #expect(try Data(contentsOf: original) == Data([1]))
    let expired = try #require(images[1].fileURL)
    #expect(!FileManager.default.fileExists(atPath: expired.path))
    let missing = try #require(images[3].fileURL)
    try FileManager.default.removeItem(at: missing)
    #expect(await AssetStore(rootURL: root).recentAssets(limit: 1) == [images[2]])
}

@Test("Manual removal commits only confirmed IDs, protects open captures and repairs the latest pointer")
@MainActor func removeHistorySnapshot() async throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = root.appendingPathComponent("export.png")
    try Data([2]).write(to: original)
    let store = AssetStore(rootURL: root)
    let coordinator = CaptureCoordinator(provider: SampleCapture(file: original), assetStore: store)
    let protected = try await store.register(CaptureAsset(createdAt: .distantPast, mode: .region,
        pixelWidth: 1, pixelHeight: 1, scale: 1, fileURL: original))
    let redacted = try await store.register(CaptureAsset(mode: .region, pixelWidth: 1, pixelHeight: 1,
        scale: 1, fileURL: original, thumbnailURL: original, redactedFromID: protected.id))
    let missing = try await store.register(SampleCapture(file: original).capture(mode: .display))
    try FileManager.default.removeItem(at: #require(missing.fileURL))
    coordinator.useRegisteredAsset(redacted)
    let snapshot = Set(await store.allAssets().map(\.id))
    let newer = try await store.register(SampleCapture(file: original).capture(mode: .display))
    let deleted = try await store.remove(snapshot.union([UUID()]), keeping: [protected.id])
    #expect(deleted == [missing.id, redacted.id])
    await coordinator.restoreLatest(removing: deleted)
    #expect(coordinator.latestAsset == newer)
    let reopened = AssetStore(rootURL: root)
    #expect(await reopened.allAssets().map(\.id) == [newer.id, protected.id])
    #expect(await reopened.asset(for: protected.id)?.hasRedactedExport == true)
    for file in [redacted.fileURL, redacted.thumbnailURL] {
        let url = try #require(file)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
    #expect(try await store.remove(snapshot, keeping: [protected.id]).isEmpty)
    let remaining = try await store.remove([newer.id, protected.id], keeping: [])
    await coordinator.restoreLatest(removing: remaining)
    #expect(coordinator.latestAsset == nil)
    #expect(await AssetStore(rootURL: root).allAssets().isEmpty)
    #expect(try Data(contentsOf: original) == Data([2]))
}
