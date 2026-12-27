import CryptoKit
import Foundation

public enum ClipContent: Codable, Sendable, Equatable {
    case text(String)
    case link(String)
    case files([URL])
    case png(Data)

    public var size: Int {
        switch self {
        case .text(let text), .link(let text): text.utf8.count
        case .files(let urls): urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
        case .png(let data): data.count
        }
    }
}

public struct ClipboardEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let content: ClipContent
    public fileprivate(set) var date: Date
    public fileprivate(set) var favorite: Bool
}

/// Accessed only by the pasteboard worker. One encrypted file per item keeps
/// copying a line of text independent of the size of previous screenshots.
public struct ClipboardHistory: Sendable {
    public enum Failure: Error { case invalidArchive, full }
    public static let maxItemBytes = 12 * 1024 * 1024
    public private(set) var entries: [ClipboardEntry] = []
    private let directory: URL
    private let key: SymmetricKey
    private let byteLimit: Int

    public init(directory: URL, key: SymmetricKey, byteLimit: Int = 64 * 1024 * 1024) throws {
        self.directory = directory
        self.key = key
        self.byteLimit = byteLimit
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        var total = 0
        for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            where url.pathExtension == "lumaclip" {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= Self.maxItemBytes + 65536 else { throw Failure.invalidArchive }
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            let data = try AES.GCM.open(box, using: key)
            let entry = try PropertyListDecoder().decode(ClipboardEntry.self, from: data)
            total += entry.content.size
            guard url.lastPathComponent == file(entry.id).lastPathComponent,
                  total <= byteLimit + Self.maxItemBytes, entries.count < 501 else { throw Failure.invalidArchive }
            entries.append(entry)
        }
        sort()
    }

    public mutating func record(_ value: ClipContent, days: Int, limit: Int, now: Date = .now) throws {
        guard (1...Self.maxItemBytes).contains(value.size) else { return }
        var item = entries.first { $0.content == value }
            ?? ClipboardEntry(id: UUID(), content: value, date: now, favorite: false)
        item.date = now
        if !item.favorite {
            let favorites = entries.filter(\.favorite)
            guard favorites.count < limit,
                  favorites.reduce(item.content.size, { $0 + $1.content.size }) <= byteLimit else { throw Failure.full }
        }
        try update(item, days: days, limit: limit, now: now)
    }

    public mutating func toggleFavorite(_ id: UUID, days: Int, limit: Int, now: Date = .now) throws {
        guard var item = entries.first(where: { $0.id == id }) else { return }
        item.favorite.toggle()
        try update(item, days: days, limit: limit, now: now)
    }

    private mutating func update(_ item: ClipboardEntry, days: Int, limit: Int, now: Date) throws {
        let data = try PropertyListEncoder().encode(item)
        guard let encrypted = try AES.GCM.seal(data, using: key).combined,
              encrypted.count <= Self.maxItemBytes + 65536 else { throw Failure.invalidArchive }
        try encrypted.write(to: file(item.id), options: .atomic)
        entries.removeAll { $0.id == item.id }
        entries.append(item)
        sort()
        try trim(days: days, limit: limit, now: now)
    }

    public mutating func trim(days: Int, limit: Int, now: Date = .now) throws {
        var bytes = 0
        let remove = entries.enumerated().compactMap { index, entry -> UUID? in
            bytes += entry.content.size
            let expired = now.timeIntervalSince(entry.date) >= Double(days) * 86400
            return !entry.favorite && (expired || index >= limit || bytes > byteLimit) ? entry.id : nil
        }
        try delete(Set(remove))
    }

    public mutating func delete(_ ids: Set<UUID>) throws {
        for id in entries.map(\.id) where ids.contains(id) {
            try FileManager.default.removeItem(at: file(id))
            entries.removeAll { $0.id == id }
        }
    }

    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".lumaclip")
    }

    private mutating func sort() {
        entries.sort { $0.favorite != $1.favorite ? $0.favorite : $0.date > $1.date }
    }
}
