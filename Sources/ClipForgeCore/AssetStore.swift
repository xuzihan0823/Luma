import Foundation

public enum AssetStoreError: Error, LocalizedError, Sendable {
    case invalidFile(URL)

    public var errorDescription: String? {
        switch self {
        case let .invalidFile(url):
            return "截图文件不存在或不是普通文件：\(url.path)"
        }
    }
}

public actor AssetStore {
    public let rootURL: URL
    private let indexURL: URL
    private var assets: [UUID: CaptureAsset]

    public init() {
        self.init(rootURL: Self.defaultRootURL)
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL
        self.indexURL = rootURL.appendingPathComponent("assets.json")
        self.assets = Self.loadAssets(from: indexURL)
    }

    public func register(_ asset: CaptureAsset) throws -> CaptureAsset {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let previous = assets[asset.id]
        let managedAsset = try managedAsset(for: asset)
        assets[asset.id] = managedAsset

        do {
            try persist()
        } catch {
            assets[asset.id] = previous
            cleanupFiles(for: managedAsset)
            throw error
        }

        if let previous {
            cleanupFiles(for: previous, keeping: managedAsset)
        }
        return managedAsset
    }

    public func asset(for id: UUID) -> CaptureAsset? {
        assets[id]
    }

    public func remove(_ id: UUID) throws {
        guard let asset = assets[id] else { return }
        assets.removeValue(forKey: id)

        do {
            cleanupFiles(for: asset)
            try persist()
        } catch {
            assets[id] = asset
            throw error
        }
    }

    public func allAssets() -> [CaptureAsset] {
        assets.values.sorted { $0.createdAt > $1.createdAt }
    }

    private func managedAsset(for asset: CaptureAsset) throws -> CaptureAsset {
        let fileURL = try copyIfNeeded(asset.fileURL, suffix: "image", id: asset.id)
        let thumbnailURL: URL?
        do {
            thumbnailURL = try copyIfNeeded(asset.thumbnailURL, suffix: "thumbnail", id: asset.id)
        } catch {
            cleanupFiles(for: CaptureAsset(
                id: asset.id,
                createdAt: asset.createdAt,
                mode: asset.mode,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                scale: asset.scale,
                colorSpaceName: asset.colorSpaceName,
                fileURL: fileURL
            ))
            throw error
        }
        return CaptureAsset(
            id: asset.id,
            createdAt: asset.createdAt,
            mode: asset.mode,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            scale: asset.scale,
            colorSpaceName: asset.colorSpaceName,
            fileURL: fileURL,
            thumbnailURL: thumbnailURL
        )
    }

    private func copyIfNeeded(_ source: URL?, suffix: String, id: UUID) throws -> URL? {
        guard let source else { return nil }
        var destination = rootURL.appendingPathComponent("\(id.uuidString)-\(suffix)")
        let extensionName = source.pathExtension
        if extensionName.isEmpty == false {
            destination.appendPathExtension(extensionName)
        }
        let standardizedSource = source.standardizedFileURL
        let standardizedDestination = destination.standardizedFileURL
        if standardizedSource == standardizedDestination {
            return destination
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AssetStoreError.invalidFile(source)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        if standardizedSource.pathComponents.starts(with: rootURL.standardizedFileURL.pathComponents) {
            try FileManager.default.moveItem(at: source, to: destination)
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
        return destination
    }

    private func cleanupFiles(for asset: CaptureAsset, keeping keptAsset: CaptureAsset? = nil) {
        let keptURLs = Set([keptAsset?.fileURL, keptAsset?.thumbnailURL].compactMap { $0 }.map(\.standardizedFileURL))
        let rootComponents = rootURL.standardizedFileURL.pathComponents
        for url in [asset.fileURL, asset.thumbnailURL].compactMap({ $0 }) {
            let standardizedURL = url.standardizedFileURL
            guard standardizedURL.pathComponents.starts(with: rootComponents), !keptURLs.contains(standardizedURL) else {
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                NSLog("ClipForge AssetStore 文件清理失败：\(error.localizedDescription)")
            }
        }
    }

    private func persist() throws {
        let data = try JSONEncoder().encode(Array(assets.values))
        try data.write(to: indexURL, options: .atomic)
    }

    private static func loadAssets(from indexURL: URL) -> [UUID: CaptureAsset] {
        do {
            let data = try Data(contentsOf: indexURL)
            let decoded = try JSONDecoder().decode([CaptureAsset].self, from: data)
            return Dictionary(uniqueKeysWithValues: decoded.map { ($0.id, $0) })
        } catch {
            if FileManager.default.fileExists(atPath: indexURL.path) {
                NSLog("ClipForge AssetStore 索引读取失败：\(error.localizedDescription)")
            }
            return [:]
        }
    }

    public static var defaultRootURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return applicationSupport.appendingPathComponent("ClipForge/Assets", isDirectory: true)
    }
}
