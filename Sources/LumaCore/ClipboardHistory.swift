import CryptoKit
import Foundation

public enum ClipContent: Codable, Sendable, Equatable {
    case text(String)
    case link(String)
    case files([URL])
    case png(Data)
    // Only snapshots and the encrypted metadata cache contain references.
    // The .lumaclip archive always contains the original .png payload.
    case storedPNG(size: Int, digest: Data)

    public var isImage: Bool {
        switch self {
        case .png, .storedPNG: true
        default: false
        }
    }

    public var size: Int {
        switch self {
        case .text(let text), .link(let text): text.utf8.count
        case .files(let urls): urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
        case .png(let data): data.count
        case .storedPNG(let size, _): size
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
            let entry = try autoreleasepool {
                let encrypted = try Self.archive(url)
                if let cached = cachedImage(at: url, encrypted: encrypted) { return cached }
                let original = try decode(encrypted)
                guard url.lastPathComponent == file(original.id).lastPathComponent else { throw Failure.invalidArchive }
                return snapshot(original, encrypted: encrypted)
            }
            total += entry.content.size
            guard url.lastPathComponent == file(entry.id).lastPathComponent,
                  total <= byteLimit + Self.maxItemBytes, entries.count < 501 else { throw Failure.invalidArchive }
            entries.append(entry)
        }
        sort()
    }

    private static func archive(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= maxItemBytes + 65536 else { throw Failure.invalidArchive }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private func decode(_ encrypted: Data) throws -> ClipboardEntry {
        let box = try AES.GCM.SealedBox(combined: encrypted)
        let bytes = try AES.GCM.open(box, using: key)
        let entry = try PropertyListDecoder().decode(ClipboardEntry.self, from: bytes)
        if case .storedPNG = entry.content { throw Failure.invalidArchive }
        return entry
    }

    // An optional encrypted extended attribute follows atomic replacement and
    // deletion of its image. Bind it to all ciphertext bytes so stale metadata
    // can never hide corruption, even if another version replaces the archive.
    private static let attribute = "com.clipforge.screenshot.clip-image-v1"

    private func authentication(_ encrypted: Data) -> Data {
        Data(Self.attribute.utf8) + Data(SHA256.hash(data: encrypted))
    }

    private func cachedImage(at url: URL, encrypted: Data) -> ClipboardEntry? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = getxattr(url.path, Self.attribute, &buffer, 1024, 0, XATTR_NOFOLLOW)
        guard count > 0,
              let box = try? AES.GCM.SealedBox(combined: Data(buffer.prefix(count))),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: authentication(encrypted)),
              let entry = try? PropertyListDecoder().decode(ClipboardEntry.self, from: bytes),
              case .storedPNG(let size, let digest) = entry.content,
              (1...Self.maxItemBytes).contains(size), digest.count == 32 else { return nil }
        return entry
    }

    private func snapshot(_ item: ClipboardEntry, encrypted: Data, digest: Data? = nil) -> ClipboardEntry {
        guard case .png(let png) = item.content else { return item }
        let content = ClipContent.storedPNG(size: png.count, digest: digest ?? Data(SHA256.hash(data: png)))
        let entry = ClipboardEntry(id: item.id, content: content, date: item.date, favorite: item.favorite)
        if let bytes = try? PropertyListEncoder().encode(entry),
           let metadata = try? AES.GCM.seal(bytes, using: key, authenticating: authentication(encrypted)).combined {
            _ = metadata.withUnsafeBytes {
                setxattr(file(item.id).path, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
        }
        return entry
    }

    public func imageData(for id: UUID) throws -> Data {
        guard let item = entries.first(where: { $0.id == id }),
              case .storedPNG(let size, let digest) = item.content else { throw Failure.invalidArchive }
        let original = try decode(Self.archive(file(id)))
        guard original.id == id, case .png(let png) = original.content,
              png.count == size, Data(SHA256.hash(data: png)) == digest else { throw Failure.invalidArchive }
        return png
    }

    public mutating func record(_ value: ClipContent, days: Int, limit: Int, now: Date = .now) throws {
        guard (1...Self.maxItemBytes).contains(value.size) else { return }
        let digest: Data?
        let identity: ClipContent
        switch value {
        case .storedPNG: throw Failure.invalidArchive
        case .png(let png):
            let hash = Data(SHA256.hash(data: png))
            digest = hash
            identity = .storedPNG(size: png.count, digest: hash)
        default:
            digest = nil
            identity = value
        }
        let existing = entries.first { $0.content == identity }
        let item = ClipboardEntry(id: existing?.id ?? UUID(), content: value, date: now, favorite: existing?.favorite ?? false)
        if !item.favorite {
            let favorites = entries.filter(\.favorite)
            guard favorites.count < limit,
                  favorites.reduce(item.content.size, { $0 + $1.content.size }) <= byteLimit else { throw Failure.full }
        }
        try update(item, days: days, limit: limit, now: now, digest: digest)
    }

    public mutating func toggleFavorite(_ id: UUID, days: Int, limit: Int, now: Date = .now) throws {
        guard let item = entries.first(where: { $0.id == id }) else { return }
        let content: ClipContent = item.content.isImage ? .png(try imageData(for: id)) : item.content
        let updated = ClipboardEntry(id: id, content: content, date: item.date, favorite: !item.favorite)
        try update(updated, days: days, limit: limit, now: now)
    }

    private mutating func update(_ item: ClipboardEntry, days: Int, limit: Int, now: Date, digest: Data? = nil) throws {
        let data = try PropertyListEncoder().encode(item)
        guard let encrypted = try AES.GCM.seal(data, using: key).combined,
              encrypted.count <= Self.maxItemBytes + 65536 else { throw Failure.invalidArchive }
        try encrypted.write(to: file(item.id), options: .atomic)
        entries.removeAll { $0.id == item.id }
        entries.append(snapshot(item, encrypted: encrypted, digest: digest))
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
