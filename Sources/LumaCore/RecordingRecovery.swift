import Darwin
import Foundation

public enum RecordingDiskSpace {
    public static func isLow(_ bytes: Int64?) -> Bool {
        guard let bytes else { return false }
        return bytes >= 0 && bytes < 1_000_000_000
    }

    public static func lowCapacity(at folder: URL) -> Int64? {
        // The default recording folder may not exist until the first recording.
        var path = folder.path
        while !FileManager.default.fileExists(atPath: path), path != "/", !path.isEmpty {
            path = (path as NSString).deletingLastPathComponent
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
        let bytes = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        return isLow(bytes) ? bytes : nil
    }
}

extension RecordingFile {
    // The kernel releases this lock on crash. Keep the descriptor open across pauses.
    public func holdForRecording() -> FileHandle? { Self.lock(temporary) }

    fileprivate static func lock(_ url: URL) -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        return fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// Snapshot of a single, app-named, directly contained recording. All actions
/// recheck its identity, owner and timestamps under an exclusive file lock.
public struct InterruptedRecording: Equatable, Sendable {
    public let url: URL
    public let bytes: Int64
    public let modified: Date
    private let device: dev_t
    private let inode: ino_t
    private let changeSeconds: Int
    private let changeNanos: Int

    public static func find(in folders: [URL], pending: [URL], includeLegacy: Bool = true) -> [Self] {
        var found = [URL: Self]()
        func inspect(_ url: URL) {
            guard let legacy = legacyName(url.lastPathComponent), !legacy || includeLegacy,
                  found[url] == nil, let handle = RecordingFile.lock(url) else { return }
            defer { try? handle.close() }
            guard let candidate = Self(url: url, handle: handle) else { return }
            // Older versions used only a UUID. Require an MP4 header, too.
            if legacy {
                guard let header = try? handle.read(upToCount: 8),
                      header.dropFirst(4).elementsEqual("ftyp".utf8) else { return }
            }
            found[url] = candidate
        }
        for folder in Set(folders) where folder.isFileURL {
            guard !Task.isCancelled, safeFolder(folder),
                  let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [],
                      options: [.skipsSubdirectoryDescendants]) else { continue }
            for case let url as URL in files {
                if Task.isCancelled { return [] }
                guard url.lastPathComponent.hasSuffix(".recording.mp4") else { continue }
                // Directory enumeration may expand /var to /private/var. Keep the
                // selected path identical to the one saved in preferences.
                inspect(folder.appendingPathComponent(url.lastPathComponent, isDirectory: false))
            }
        }
        for url in pending where url.isFileURL && safeFolder(url.deletingLastPathComponent()) { inspect(url) }
        return found.values.sorted { $0.modified > $1.modified }
    }

    private static func safeFolder(_ folder: URL) -> Bool {
        folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path
    }

    private static func legacyName(_ name: String) -> Bool? {
        let suffix = ".recording.mp4"
        guard name.hasPrefix("."), name.hasSuffix(suffix) else { return nil }
        let legacy = !name.hasPrefix(".Luma-")
        let id = String(name.dropFirst(legacy ? 1 : 6).dropLast(suffix.count))
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { return nil }
        return legacy
    }

    private init?(url: URL, handle: FileHandle) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { return nil }
        self.url = url
        bytes = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
        device = info.st_dev
        inode = info.st_ino
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
    }

    private func withVerifiedFile<T>(_ action: () throws -> T) throws -> T {
        guard Self.safeFolder(url.deletingLastPathComponent()), let handle = RecordingFile.lock(url),
              Self(url: url, handle: handle) == self else {
            throw CaptureError.unavailable(L10n.text("临时文件已更改、正在使用或无法访问，请重新检查。"))
        }
        defer { try? handle.close() }
        return try action()
    }

    public func validate() throws { try withVerifiedFile {} }

    public func recover() throws -> URL {
        try withVerifiedFile {
            let output = try RecordingFile(directory: url.deletingLastPathComponent(), now: modified).destination
            try FileManager.default.moveItem(at: url, to: output)
            return output
        }
    }

    public func moveToTrash(using trash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws {
        try withVerifiedFile { try trash(url) }
    }
}
