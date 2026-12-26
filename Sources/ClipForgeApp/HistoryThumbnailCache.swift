import ClipForgeCore
import CShotStitch
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// No resident bitmap cache. Decode a single bounded thumbnail at a time, independently
/// of the full preview. Older captures are filled on demand as they come into view.
actor HistoryThumbnailCache {
    static let shared = HistoryThumbnailCache()

    func image(for asset: CaptureAsset, store: AssetStore) async -> CGImage? {
        guard !Task.isCancelled, let file = asset.fileURL else { return nil }
        if let url = asset.thumbnailURL, let image = Self.decode(url, cached: true) { return image }
        let cache = store.cachedThumbnailURL(for: asset)
        if let cache, let info = try? cache.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
           info.isRegularFile == true, let size = info.fileSize, size <= 512 * 1024,
           let date = info.contentModificationDate,
           let original = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           date >= original, let image = Self.decode(cache, cached: true) {
            return image
        }
        guard !Task.isCancelled, let image = Self.decode(file, cached: false), !Task.isCancelled else { return nil }
        if cache != nil, let data = Self.encode(image), !Task.isCancelled {
            try? await store.cacheThumbnail(data, for: asset)
        }
        return image
    }

    private static func decode(_ url: URL, cached: Bool) -> CGImage? {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, w > 0,
              let h = props[kCGImagePropertyPixelHeight] as? Int, h > 0 else { return nil }
        // Read our small PNG verbatim. Recomputing an aspect-ratio target after
        // rounding to whole pixels would shrink the second display of long images.
        if cached, w <= 1024, h <= 1024, w * h <= 32768 {
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        let ratio = Double(max(w, h)) / Double(min(w, h))
        let target = Int(min(1024, 160 * sqrt(ratio)))
        let supersample = !cached && max(w, h) >= target * 2 && min(w, h) >= 2
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: supersample ? target * 2 : target,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return supersample ? halve(small) ?? small : small
    }

    /// ImageIO handles orientation and bounded decoding, Rust averages a 2× sample
    /// to avoid aliasing thin lines. Never copy raw full-resolution pixels across FFI.
    private static func halve(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w >= 2, h >= 2, w <= 2048, h <= 2048, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var data = Data(count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return luma_thumbnail_halve(base.assumingMemoryBound(to: UInt8.self), bytes.count, w, h)
        }
        let width = (w + 1) / 2, height = (h + 1) / 2
        guard ok, let provider = CGDataProvider(data: data.prefix(width * height * 4) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, image, nil)
        return CGImageDestinationFinalize(writer) ? data as Data : nil
    }
}
