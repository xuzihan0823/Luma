import ClipForgeCore
import Foundation
import ImageIO

/// Decode one pin at a time. Only visible windows own images, so closing the
/// last pin also releases its bitmap without waiting for a cache timeout.
actor PinImageLoader {
    struct Request: Hashable, Sendable {
        let url: URL
        let edge: Int

        init?(asset: CaptureAsset, size: CGSize, scale: CGFloat) {
            guard let url = asset.fileURL, size.width > 0, size.height > 0,
                  scale.isFinite, scale > 0 else { return nil }
            self.url = url
            // Bucket small wheel deltas. The decoder also checks the actual file
            // dimensions in case an older index has inaccurate metadata.
            let desired = min(8192, ceil(max(size.width, size.height) * scale / 128) * 128)
            edge = Self.limit(width: asset.pixelWidth, height: asset.pixelHeight, desired: Int(desired))
        }

        static func limit(width: Int, height: Int, desired: Int) -> Int {
            guard width > 0, height > 0 else { return desired }
            let ratio = Double(max(width, height)) / Double(min(width, height))
            let budget = min(8192, sqrt(4_000_000 * ratio))
            return min(desired, max(width, height), Int(budget))
        }
    }

    private struct Entry {
        let request: Request
        weak var image: CGImage?
    }
    private var entries: [Entry] = []

    func load(_ request: Request) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        entries.removeAll { $0.image == nil }
        if let image = entries.first(where: { $0.request == request })?.image { return image }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(request.url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = info[kCGImagePropertyPixelWidth] as? Int, w > 0,
                  let h = info[kCGImagePropertyPixelHeight] as? Int, h > 0 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Request.limit(width: w, height: h, desired: request.edge)
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  !Task.isCancelled else { return nil }
            if entries.count >= 16 { entries.removeFirst() }
            entries.append(Entry(request: request, image: image))
            return image
        }
    }
}
