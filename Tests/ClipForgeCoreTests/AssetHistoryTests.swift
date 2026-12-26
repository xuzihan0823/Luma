import Foundation
import Testing
@testable import ClipForgeCore

@Test("Equal timestamps use stable UUID ordering, including inserts and reordering an existing capture")
func assetHistoryStableCursor() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("stub.png")
    try Data([1]).write(to: source)
    let date = Date(timeIntervalSince1970: 100)
    let captures = (0..<103).map { _ in
        CaptureAsset(createdAt: date, mode: .region, pixelWidth: 1, pixelHeight: 1, scale: 1, fileURL: source)
    }
    try JSONEncoder().encode(captures).write(to: directory.appendingPathComponent("assets.json"))
    let store = AssetStore(rootURL: directory)
    let first = await store.history(updating: AssetHistory())
    #expect(first.items.map(\.id) == Array(captures.map(\.id).sorted().prefix(50)))
    let deleted = try #require(first.items.last)
    try await store.remove(deleted.id)
    let later = try #require(captures.max { $0.id < $1.id })
    let moved = try await store.register(CaptureAsset(
        id: later.id, createdAt: date.addingTimeInterval(1), mode: .region,
        pixelWidth: 1, pixelHeight: 1, scale: 1, fileURL: source
    ))
    let next = await store.history(updating: first, loadMore: true)
    #expect(next.items.first == moved && next.hasMore)
    #expect(!next.items.contains(deleted))
    let final = await store.history(updating: next, loadMore: true)
    let reopened = await AssetStore(rootURL: directory).allAssets()
    #expect(!final.hasMore && final.items == reopened && final.items.count == 102)
    #expect(FileManager.default.fileExists(atPath: source.path))
}
