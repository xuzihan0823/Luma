import Foundation

public enum AssetStoreError: Error, LocalizedError, Sendable {
    case invalidFile(URL)
    case unreadableIndex

    public var errorDescription: String? {
        switch self {
        case let .invalidFile(url):
            return "截图文件不存在或不是普通文件：\(url.path)"
        case .unreadableIndex:
            return "无法读取截图历史，已保留原索引。请检查存储目录和文件权限后重新启动。"
        }
    }
}

public actor AssetStore {
    public nonisolated let rootURL: URL
    private let indexURL: URL
    private var assets: [UUID: CaptureAsset]
    private let indexReadable: Bool

    public init() {
        self.init(rootURL: Self.defaultRootURL)
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL
        self.indexURL = rootURL.appendingPathComponent("assets.json")
        let loaded = Self.loadAssets(from: indexURL)
        self.assets = loaded ?? [:]
        self.indexReadable = loaded != nil
    }

    public func register(_ asset: CaptureAsset) throws -> CaptureAsset {
        guard indexReadable else { throw AssetStoreError.unreadableIndex }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let previous = assets[asset.id]
        var created: [URL] = []
        do {
            let file = try stage(asset.fileURL, previous: previous?.fileURL, suffix: "image", id: asset.id, created: &created)
            let thumbnail = try stage(asset.thumbnailURL, previous: previous?.thumbnailURL, suffix: "thumbnail", id: asset.id, created: &created)
            var managed = CaptureAsset(
                id: asset.id, createdAt: asset.createdAt, mode: asset.mode,
                pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
                scale: asset.scale, colorSpaceName: asset.colorSpaceName,
                fileURL: file, thumbnailURL: thumbnail, redactedFromID: asset.redactedFromID
            )
            managed.hasRedactedExport = previous?.hasRedactedExport ?? asset.hasRedactedExport
            if managed == previous { return managed }
            var updated = assets
            updated[asset.id] = managed
            if let source = managed.redactedFromID, source != asset.id {
                updated[source]?.hasRedactedExport = true
            }
            try commit(updated)
            if let previous { cleanupFiles(for: previous, keeping: managed) }
            return managed
        } catch {
            for url in created { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    public func markRedactionSource(_ id: UUID) throws {
        guard let asset = assets[id], asset.hasRedactedExport != true else { return }
        var updated = assets
        updated[id]?.hasRedactedExport = true
        try commit(updated)
    }

    public func asset(for id: UUID) -> CaptureAsset? {
        assets[id]
    }

    public static func stagingURL(in directory: URL, for id: UUID) -> URL {
        directory.appendingPathComponent("incoming-\(id.uuidString).png")
    }

    /// Only the screen provider's staging PNG for this capture is consumed. External inputs are borrowed.
    func registerCapture(_ asset: CaptureAsset) throws -> CaptureAsset {
        defer {
            if let url = asset.fileURL,
               url.standardizedFileURL == Self.stagingURL(in: rootURL, for: asset.id).standardizedFileURL,
               (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return try register(asset)
    }

    public func remove(_ id: UUID) throws {
        try remove([id], keeping: [])
    }

    /// Only delete the confirmed snapshot. A capture registered during confirmation must survive.
    @discardableResult
    public func remove(_ ids: Set<UUID>, keeping protected: Set<UUID>) throws -> Set<UUID> {
        guard indexReadable else { throw AssetStoreError.unreadableIndex }
        let removed = ids.subtracting(protected).compactMap { assets[$0] }
        guard !removed.isEmpty else { return [] }
        var updated = assets
        for item in removed { updated.removeValue(forKey: item.id) }
        try commit(updated)
        for item in removed { cleanupFiles(for: item) }
        return Set(removed.map(\.id))
    }

    public func allAssets() -> [CaptureAsset] {
        assets.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func recentAssets(limit: Int) -> [CaptureAsset] {
        Array(allAssets().lazy.filter { asset in
            guard let file = asset.fileURL else { return false }
            return FileManager.default.isReadableFile(atPath: file.path)
                && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.prefix(max(0, limit)))
    }

    /// Commit a single index revision before retiring any files. Open pins and editors keep their assets.
    @discardableResult
    public func prune(since start: Date, before cutoff: Date, keeping protected: Set<UUID>) throws -> Set<UUID> {
        let expired = assets.values.lazy.filter { $0.createdAt >= start && $0.createdAt < cutoff }
        return try remove(Set(expired.map(\.id)), keeping: protected)
    }

    private func stage(_ source: URL?, previous: URL?, suffix: String, id: UUID, created: inout [URL]) throws -> URL? {
        guard let source else { return nil }
        guard source.isFileURL, (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw AssetStoreError.invalidFile(source)
        }
        if source.standardizedFileURL == previous?.standardizedFileURL { return source }
        // Keep the previous revision intact until both the image and thumbnail have been staged.
        let name = "\(id.uuidString)-\(suffix)-\(UUID().uuidString)"
        var destination = rootURL.appendingPathComponent(name)
        if !source.pathExtension.isEmpty { destination.appendPathExtension(source.pathExtension) }
        try FileManager.default.copyItem(at: source, to: destination)
        created.append(destination)
        return destination
    }

    private func cleanupFiles(for asset: CaptureAsset, keeping keptAsset: CaptureAsset? = nil) {
        let keptURLs = Set([keptAsset?.fileURL, keptAsset?.thumbnailURL].compactMap { $0 }.map(\.standardizedFileURL))
        for url in [asset.fileURL, asset.thumbnailURL].compactMap({ $0 }) {
            let standardizedURL = url.standardizedFileURL
            let name = url.deletingPathExtension().lastPathComponent
            let isManaged = ["image", "thumbnail"].contains { suffix in
                let prefix = "\(asset.id.uuidString)-\(suffix)"
                return name == prefix || (name.hasPrefix(prefix + "-") && UUID(uuidString: String(name.dropFirst(prefix.count + 1))) != nil)
            }
            guard isManaged, !keptURLs.contains(standardizedURL),
                  standardizedURL.deletingLastPathComponent().path == rootURL.standardizedFileURL.path,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                NSLog("ClipForge AssetStore 文件清理失败：\(error.localizedDescription)")
            }
        }
    }

    private func commit(_ updated: [UUID: CaptureAsset]) throws {
        guard indexReadable else { throw AssetStoreError.unreadableIndex }
        let data = try JSONEncoder().encode(Array(updated.values))
        try data.write(to: indexURL, options: .atomic)
        assets = updated
    }

    private static func loadAssets(from indexURL: URL) -> [UUID: CaptureAsset]? {
        do {
            let data = try Data(contentsOf: indexURL)
            let decoded = try JSONDecoder().decode([CaptureAsset].self, from: data)
            var loaded: [UUID: CaptureAsset] = [:]
            for asset in decoded {
                guard loaded.updateValue(asset, forKey: asset.id) == nil else { throw AssetStoreError.unreadableIndex }
            }
            return loaded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        } catch {
            NSLog("ClipForge AssetStore 索引读取失败：\(error.localizedDescription)")
            return nil
        }
    }

    public static var defaultRootURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return applicationSupport.appendingPathComponent("ClipForge/Assets", isDirectory: true)
    }
}
