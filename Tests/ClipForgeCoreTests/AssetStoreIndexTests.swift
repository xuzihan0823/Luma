import Darwin
import Foundation
import Testing
@testable import ClipForgeCore

struct AssetStoreIndexTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var index: URL { root.appendingPathComponent("assets.json") }

    private func capture(_ timestamp: Int, file: URL? = nil) -> CaptureAsset {
        CaptureAsset(createdAt: Date(timeIntervalSince1970: Double(timestamp)), mode: .region,
                     pixelWidth: 2, pixelHeight: 3, scale: 1, fileURL: file)
    }

    @Test("Actor initialization defers reading, and ordinary appends remain readable as the legacy JSON array")
    func incrementalAppend() async throws {
        let fm = FileManager.default
        let store = AssetStore(rootURL: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var records = (0..<250).map { capture($0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let previous = try encoder.encode(records)
        try previous.write(to: index)
        #expect(await store.allAssetIDs() == Set(records.map(\.id)))
        let clone = root.appendingPathComponent("previous.json")
        let supportsCloning = clonefile(index.path, clone.path, 0) == 0
        for n in 250..<255 { records.append(try await store.register(capture(n))) }
        let published = try Data(contentsOf: index)
        if supportsCloning {
            #expect(try Data(contentsOf: clone) == previous)
            #expect(published.starts(with: previous.dropLast()))
        }
        let legacy = try JSONDecoder().decode([CaptureAsset].self, from: published)
        #expect(Set(legacy) == Set(records) && legacy.count == records.count)
        let reopened = AssetStore(rootURL: root)
        #expect(await reopened.allAssets() == Array(records.reversed()))
        #expect(try fm.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test("An index replaced after opening blocks both incremental and full commits without losing files")
    func changedAfterLoading() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        try Data([1, 2]).write(to: source)
        let store = AssetStore(rootURL: root)
        let old = try await store.register(capture(1, file: source))
        let damaged = Data(repeating: 42, count: try Data(contentsOf: index).count)
        try damaged.write(to: index, options: .atomic)
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
        await #expect(throws: AssetStoreError.self) { try await store.register(capture(2, file: source)) }
        await #expect(throws: AssetStoreError.self) { try await store.markRedactionSource(old.id) }
        await #expect(throws: AssetStoreError.self) { try await store.remove(old.id) }
        #expect(try Data(contentsOf: index) == damaged)
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == before)
        #expect(await store.allAssets() == [old])
        #expect(try Data(contentsOf: #require(old.fileURL)) == Data([1, 2]))
    }

    @Test("Replacing a loaded index with a symlink cannot change the external target")
    func linkReplacement() async throws {
        let fm = FileManager.default
        let store = AssetStore(rootURL: root)
        defer { try? fm.removeItem(at: root) }
        let first = try await store.register(capture(1))
        let other = root.appendingPathComponent("unrelated.json")
        try fm.moveItem(at: index, to: other)
        let original = try Data(contentsOf: other)
        try fm.createSymbolicLink(at: index, withDestinationURL: other)
        await #expect(throws: AssetStoreError.self) { try await store.register(capture(2)) }
        await #expect(throws: AssetStoreError.self) { try await store.remove(first.id) }
        await #expect(throws: AssetStoreError.self) { try await AssetStore(rootURL: root).register(capture(3)) }
        #expect(try Data(contentsOf: other) == original)
        #expect(try fm.destinationOfSymbolicLink(atPath: index.path) == other.path)
    }

    @Test("A duplicated legacy ID blocks writes, and a restored snapshot accepts appends after reopening")
    func restoreSnapshot() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let old = capture(1)
        let duplicate = try JSONEncoder().encode([old, old])
        try duplicate.write(to: index)
        let store = AssetStore(rootURL: root)
        await #expect(throws: AssetStoreError.self) { try await store.register(capture(2)) }
        #expect(try Data(contentsOf: index) == duplicate)
        let legacy = try JSONEncoder().encode([old]) + Data("\n".utf8)
        try legacy.write(to: index, options: .atomic)
        let reopened = AssetStore(rootURL: root)
        let second = try await reopened.register(capture(2))
        let third = try await reopened.register(capture(3))
        #expect(await AssetStore(rootURL: root).allAssets() == [third, second, old])
        try await reopened.remove([old.id, second.id, third.id], keeping: [])
        let final = try await reopened.register(capture(4))
        #expect(await AssetStore(rootURL: root).allAssets() == [final])
    }
}
