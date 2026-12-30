import CryptoKit
import Foundation
import Testing
@testable import LumaCore

struct ClipboardHistoryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let key = SymmetricKey(size: .bits256)

    @Test func encryptedReloadAndDeduplication() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try ClipboardHistory(directory: root, key: key)
        let value = "Luma private test value"
        try history.record(.text(value), days: 7, limit: 10)
        let id = try #require(history.entries.first?.id)
        try history.toggleFavorite(id, days: 7, limit: 10)
        try history.record(.text(value), days: 7, limit: 10)
        let url = root.appendingPathComponent(id.uuidString + ".lumaclip")
        let bytes = try Data(contentsOf: url)
        #expect(bytes.range(of: Data(value.utf8)) == nil)
        #expect(throws: (any Error).self) { try ClipboardHistory(directory: root, key: SymmetricKey(size: .bits256)) }
        #expect(try Data(contentsOf: url) == bytes)
        var reopened = try ClipboardHistory(directory: root, key: key)
        #expect(reopened.entries.count == 1)
        #expect(reopened.entries.first?.favorite == true)
        #expect(reopened.entries.first?.content == .text(value))
        try reopened.delete([id])
        #expect(try ClipboardHistory(directory: root, key: key).entries.isEmpty)
    }

    @Test func reducingLimitStillAllowsRemovingFavorites() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try ClipboardHistory(directory: root, key: key)
        for text in ["A", "B"] {
            try history.record(.text(text), days: 1, limit: 2)
            let item = try #require(history.entries.last)
            try history.toggleFavorite(item.id, days: 1, limit: 2)
        }
        try history.trim(days: 1, limit: 1)
        #expect(history.entries.count == 2)
        let first = try #require(history.entries.first)
        try history.toggleFavorite(first.id, days: 1, limit: 1)
        #expect(history.entries.count == 1)
        #expect(history.entries.first?.id != first.id)
    }

    @Test func retentionCapacityAndExternalFiles() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try ClipboardHistory(directory: root, key: key, byteLimit: 512)
        let original = root.appendingPathComponent("untouched.txt")
        try Data([4]).write(to: original)
        let start = Date.now
        try history.record(.files([original]), days: 1, limit: 2, now: start)
        let id = try #require(history.entries.first?.id)
        try history.toggleFavorite(id, days: 1, limit: 2, now: start)
        try history.record(.text("old"), days: 1, limit: 2, now: start.addingTimeInterval(1))
        try history.record(.text("new"), days: 1, limit: 2, now: start.addingTimeInterval(2))
        #expect(history.entries.map(\.content) == [.files([original]), .text("new")])
        #expect(throws: ClipboardHistory.Failure.self) {
            try history.record(.png(Data(repeating: 0, count: 512)), days: 1, limit: 2)
        }
        try history.trim(days: 1, limit: 2, now: start.addingTimeInterval(90000))
        #expect(history.entries.map(\.id) == [id])
        try history.delete([id])
        #expect(try Data(contentsOf: original) == Data([4]))
    }
}

extension ClipboardHistoryTests {
    @Test func deferredImageSurvivesLegacyReloadFavoriteAndDeduplication() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try ClipboardHistory(directory: root, key: key)
        let png = Data(repeating: 77, count: 512 * 1024)
        try history.record(.png(png), days: 7, limit: 10)
        let item = try #require(history.entries.first)
        #expect(item.content == .storedPNG(size: png.count, digest: Data(SHA256.hash(data: png))))
        let url = root.appendingPathComponent(item.id.uuidString + ".lumaclip")
        let bytes = try Data(contentsOf: url)
        let payload = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        let original = try PropertyListDecoder().decode(ClipboardEntry.self, from: payload)
        #expect(original.content == .png(png))
        // Simulate a pre-cache archive and ensure reading it never rewrites its contents.
        try bytes.write(to: url, options: .atomic)
        var migrated = try ClipboardHistory(directory: root, key: key)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(migrated.entries == [item])
        #expect(try migrated.imageData(for: item.id) == png)
        try migrated.toggleFavorite(item.id, days: 7, limit: 10)
        try migrated.record(.png(png), days: 7, limit: 10)
        var reopened = try ClipboardHistory(directory: root, key: key)
        #expect(reopened.entries.count == 1 && reopened.entries.first?.favorite == true)
        #expect(try reopened.imageData(for: item.id) == png)
        try reopened.delete([item.id])
        #expect(throws: (any Error).self) { try reopened.imageData(for: item.id) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func imageMetadataCannotHideCorruptionOrReplacement() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try ClipboardHistory(directory: root, key: key)
        try history.record(.png(Data(repeating: 12, count: 2048)), days: 1, limit: 10)
        let id = try #require(history.entries.first?.id)
        let url = root.appendingPathComponent(id.uuidString + ".lumaclip")
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: 120)
        let byte = try #require(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: 120)
        try handle.write(contentsOf: [byte ^ 1])
        try handle.close()
        #expect(throws: (any Error).self) { try history.imageData(for: id) }
        #expect(throws: (any Error).self) { try ClipboardHistory(directory: root, key: key) }
        #expect(throws: (any Error).self) { try history.toggleFavorite(id, days: 1, limit: 10) }
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
