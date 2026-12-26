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

/// The readable rows already displayed by a history panel, plus its position in the sorted index.
public struct AssetHistory: Sendable {
    public fileprivate(set) var items: [CaptureAsset] = []
    public fileprivate(set) var hasMore = false
    public fileprivate(set) var hasRecords = false
    fileprivate var nextIndex = 0
    fileprivate var revision: UUID?

    public init() {}
}

public actor AssetStore {
    public nonisolated let rootURL: URL
    private let indexURL: URL
    private var assets: [UUID: CaptureAsset]
    private let indexReadable: Bool
    private var historyOrder: [UUID]?
    private var historyRevision = UUID()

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
            if historyOrder != nil, previous?.createdAt != managed.createdAt {
                if previous != nil { historyOrder?.removeAll { $0 == managed.id } }
                let index = insertionIndex(for: managed)
                historyOrder?.insert(managed.id, at: index)
            }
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
        let removedIDs = Set(removed.map(\.id))
        historyOrder?.removeAll { removedIDs.contains($0) }
        for item in removed { cleanupFiles(for: item) }
        return removedIDs
    }

    public func allAssetIDs() -> Set<UUID> { Set(assets.keys) }

    public func allAssets() -> [CaptureAsset] {
        orderedIDs().compactMap { assets[$0] }
    }

    public func recentAssets(limit: Int) -> [CaptureAsset] {
        Array(orderedIDs().lazy.compactMap { self.assets[$0] }.filter(Self.isReadable).prefix(max(0, limit)))
    }

    /// A normal scroll reads only the next 50 rows. After a mutation, reconcile through the
    /// previous last row so a new capture never pushes a selected row out of the loaded range.
    public func history(
        updating current: AssetHistory, loadMore: Bool = false, recheckFiles: Bool = false
    ) -> AssetHistory {
        let pageSize = 50
        let order = orderedIDs()
        var result = current
        if current.revision != historyRevision || recheckFiles {
            result = AssetHistory()
            result.revision = historyRevision
            result.hasRecords = !order.isEmpty
            if let last = current.items.last {
                var known = current.items[...]
                result.items.reserveCapacity(known.count)
                for id in order {
                    guard !Task.isCancelled else { return current }
                    guard let item = assets[id], !Self.newer(last, item) else { break }
                    result.nextIndex += 1
                    while let old = known.first, Self.newer(old, item) { known.removeFirst() }
                    if (!recheckFiles && known.first == item) || Self.isReadable(item) {
                        result.items.append(item)
                    }
                }
            }
        }
        let target = max(pageSize, current.items.count, result.items.count) + (loadMore ? pageSize : 0)
        while result.nextIndex < order.count, result.items.count < target {
            guard !Task.isCancelled else { return current }
            let id = order[result.nextIndex]
            result.nextIndex += 1
            if let asset = assets[id], Self.isReadable(asset) { result.items.append(asset) }
        }
        result.hasMore = result.nextIndex < order.count
        return result
    }

    private static func isReadable(_ asset: CaptureAsset) -> Bool {
        guard let file = asset.fileURL else { return false }
        return FileManager.default.isReadableFile(atPath: file.path)
            && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func newer(_ lhs: CaptureAsset, _ rhs: CaptureAsset) -> Bool {
        lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt > rhs.createdAt
    }

    private func orderedIDs() -> [UUID] {
        if let historyOrder { return historyOrder }
        let order = assets.values.sorted(by: Self.newer).map(\.id)
        historyOrder = order
        return order
    }

    private func insertionIndex(for asset: CaptureAsset) -> Int {
        let order = orderedIDs()
        var low = 0
        var high = order.count
        while low < high {
            let mid = (low + high) / 2
            if let other = assets[order[mid]], Self.newer(other, asset) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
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
        if asset.fileURL != keptAsset?.fileURL { removeCachedThumbnail(for: asset) }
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
        historyRevision = UUID()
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
