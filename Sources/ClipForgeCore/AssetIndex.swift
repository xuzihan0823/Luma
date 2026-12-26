import Darwin
import Foundation

/// Owned by AssetStore. Keep the legacy JSON array readable by older Luma builds.
final class AssetIndex {
    private let url: URL
    private var version: Version?
    private var canAppend = false
    private(set) var isReadable = false
    private(set) var assets: [UUID: CaptureAsset] = [:]
    private(set) var revision = UUID()

    init(rootURL: URL) {
        url = rootURL.appendingPathComponent("assets.json")
        do {
            version = try Version.read(url)
            if version != nil {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let records = try JSONDecoder().decode([CaptureAsset].self, from: data)
                var loaded: [UUID: CaptureAsset] = [:]
                loaded.reserveCapacity(records.count)
                for record in records {
                    guard loaded.updateValue(record, forKey: record.id) == nil else {
                        throw AssetStoreError.unreadableIndex
                    }
                }
                guard try Version.read(url) == version else { throw AssetStoreError.unreadableIndex }
                assets = loaded
                // Noncanonical encodings and trailing whitespace get a normal rewrite once.
                canAppend = !loaded.isEmpty && data.first == 0x5B && data.last == 0x5D
            }
            isReadable = true
        } catch {
            NSLog("ClipForge AssetStore 索引读取失败，已保留原索引。")
        }
    }

    /// APFS clones share unchanged blocks. Change only the closing bracket in the private
    /// copy, then publish the complete array in one rename. Never append to the live file.
    func append(_ asset: CaptureAsset) throws {
        guard isReadable, try Version.read(url) == version else { throw AssetStoreError.unreadableIndex }
        let staged = stagingURL
        if canAppend, let version, clonefile(url.path, staged.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            defer { try? FileManager.default.removeItem(at: staged) }
            guard try Version.read(staged)?.size == version.size else { throw AssetStoreError.unreadableIndex }
            var tail = try JSONEncoder().encode([asset])
            tail[0] = 0x2C // [item] becomes ,item]
            let fd = open(staged.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(version.size - 1))
            try handle.write(contentsOf: tail)
            try handle.synchronize()
            try publish(staged)
            assets[asset.id] = asset
        } else {
            // Initial creation and volumes without clonefile support.
            var updated = assets
            updated[asset.id] = asset
            try replace(with: updated)
        }
    }

    func replace(with updated: [UUID: CaptureAsset]) throws {
        let staged = stagingURL
        let data = try JSONEncoder().encode(Array(updated.values))
        try data.write(to: staged, options: .atomic)
        defer { try? FileManager.default.removeItem(at: staged) }
        try publish(staged)
        assets = updated
        canAppend = !updated.isEmpty
    }

    private var stagingURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(".assets-\(UUID().uuidString).tmp")
    }

    private func publish(_ staged: URL) throws {
        guard isReadable, let next = try Version.read(staged), try Version.read(url) == version else {
            throw AssetStoreError.unreadableIndex
        }
        guard rename(staged.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        version = next
        revision = UUID()
    }

    /// Reject an index replaced or edited after loading, including a symlink or directory.
    private struct Version: Equatable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        static func read(_ url: URL) throws -> Version? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw AssetStoreError.unreadableIndex
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw AssetStoreError.unreadableIndex }
            return Version(inode: info.st_ino, size: info.st_size,
                           seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }
    }
}
