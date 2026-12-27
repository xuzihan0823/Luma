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
