import Foundation

extension AssetStore {
    /// A disposable sidecar for a single immutable, managed image revision.
    /// Its name is independent of the user's exports and needs no index rewrite.
    public nonisolated func cachedThumbnailURL(for asset: CaptureAsset) -> URL? {
        guard let file = asset.fileURL, file.isFileURL,
              file.standardizedFileURL.deletingLastPathComponent().path == rootURL.standardizedFileURL.path else { return nil }
        let name = file.deletingPathExtension().lastPathComponent
        let prefix = "\(asset.id.uuidString)-image-"
        guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { return nil }
        return rootURL.appendingPathComponent(".\(name).luma-thumb.png")
    }

    /// Serialize publishing with deletion. A late decode cannot recreate a discarded thumbnail.
    public func cacheThumbnail(_ data: Data, for item: CaptureAsset) throws {
        guard asset(for: item.id)?.fileURL == item.fileURL, let url = cachedThumbnailURL(for: item),
              let file = item.fileURL, (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              !data.isEmpty, data.count <= 512 * 1024 else { return }
        try data.write(to: url, options: .atomic)
    }

    func removeCachedThumbnail(for item: CaptureAsset) {
        guard let url = cachedThumbnailURL(for: item),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { NSLog("Luma 缩略图清理失败，错误码 %ld", (error as NSError).code) }
    }
}
