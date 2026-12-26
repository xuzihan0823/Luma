import ClipForgeCore
import CoreGraphics
import ImageIO
import Foundation

struct BlurPreviewRegion: Equatable, Sendable {
    let bounds: ClipForgeCore.NormalizedRect
    let maxEdge: Int

    // Map AppKit's bottom-left coordinates into top-left image fractions. A
    // small margin keeps the previous tile useful during short pans.
    init?(imageRect: CGRect, viewport: CGRect, backingScale: CGFloat, source: CGSize) {
        let visible = imageRect.intersection(viewport.insetBy(dx: -24, dy: -24))
        guard !visible.isEmpty, imageRect.width > 0, imageRect.height > 0,
              source.width > 0, source.height > 0 else { return nil }
        let sourceEdge = max(source.width, source.height)
        let budget = sqrt(4_000_000 / (source.width * source.height))
        let desired = ceil(max(imageRect.width, imageRect.height) * backingScale)
        let edge = min(8192, sourceEdge * min(1, budget), desired)
        guard edge > CGFloat(BlurPreviewDecoder.baseEdge) else { return nil }
        maxEdge = Int(edge)
        bounds = .init(x: (visible.minX - imageRect.minX) / imageRect.width,
                       y: (imageRect.maxY - visible.maxY) / imageRect.height,
                       width: visible.width / imageRect.width, height: visible.height / imageRect.height)
    }
}

/// Decode independently of the render queue so a slow zoom request cannot
/// delay a new brush stroke on the small, already decoded base.
actor BlurPreviewDecoder {
    static let baseEdge = 1440

    struct Thumbnail: Sendable {
        let image: CGImage
        let sourceSize: CGSize
    }

    func load(_ url: URL, maxEdge: Int = baseEdge) throws -> Thumbnail {
        try Task.checkCancellation()
        return try autoreleasepool {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? CGFloat, width > 0,
                  let height = info[kCGImagePropertyPixelHeight] as? CGFloat, height > 0,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw RedactionRendererError.invalidImage
            }
            try Task.checkCancellation()
            return Thumbnail(image: image, sourceSize: CGSize(width: width, height: height))
        }
    }

    // The Vision worker opens the URL itself. Keep only a lazy, uncached
    // full-resolution handle for the detector's in-process fallback.
    static func detect(_ url: URL) async throws -> SmartRedactionDetectionResult {
        try Task.checkCancellation()
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options) else {
            throw RedactionRendererError.invalidImage
        }
        return try await SmartRedactionDetector().detect(image: image, fileURL: url)
    }
}

actor BlurPreviewRenderer {
    private lazy var renderer = RedactionRenderer()

    func render(_ image: CGImage, items: [RedactionItem]) throws -> CGImage {
        try Task.checkCancellation()
        // The region overload materializes pixels here, before AppKit draws.
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return try autoreleasepool { try renderer.render(image: image, items: items, region: full) }
    }

    struct Detail: Sendable {
        let image: CGImage
        let bounds: ClipForgeCore.NormalizedRect
    }

    func detail(_ image: CGImage, region: BlurPreviewRegion, items: [RedactionItem]) throws -> Detail {
        try Task.checkCancellation()
        let pixels = region.bounds.pixelRect(width: image.width, height: image.height)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // Composite using global coordinates before cropping, including strokes
        // that enter or leave the viewport and filters sampling beyond its edges.
        defer { renderer.releaseCaches() }
        let result = try autoreleasepool {
            try renderer.render(image: image, items: items, region: pixels)
        }
        return Detail(image: result, bounds: .init(pixelRect: pixels, pixelWidth: image.width, pixelHeight: image.height))
    }
}

/// Protect edits immediately while Core Image is still composing them. Use the
/// same quadratic path as the renderer and expand edges to cover antialiasing.
enum BlurPendingMask {
    static func draw(_ items: [RedactionItem], in rect: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.setFillColor(gray: 0, alpha: 1)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        func point(_ p: NormalizedPoint) -> CGPoint {
            CGPoint(x: rect.minX + p.x * rect.width, y: rect.maxY - p.y * rect.height)
        }
        for item in items {
            switch item.geometry {
            case let .rect(box):
                let area = CGRect(x: rect.minX + box.x * rect.width, y: rect.maxY - box.maxY * rect.height,
                                  width: box.width * rect.width, height: box.height * rect.height)
                guard !area.isEmpty else { context.fill(rect); return }
                context.fill(area.insetBy(dx: -1, dy: -1))
            case let .stroke(points, width):
                guard let first = points.first, width.isFinite, width > 0 else { context.fill(rect); return }
                let diameter = max(2, width * min(rect.width, rect.height)) + 2
                var previous = point(first)
                if points.count == 1 {
                    context.fillEllipse(in: CGRect(x: previous.x - diameter / 2, y: previous.y - diameter / 2,
                                                   width: diameter, height: diameter))
                    continue
                }
                context.setLineWidth(diameter)
                context.beginPath()
                context.move(to: previous)
                for p in points.dropFirst() {
                    let next = point(p)
                    context.addQuadCurve(to: CGPoint(x: (previous.x + next.x) / 2, y: (previous.y + next.y) / 2),
                                         control: previous)
                    previous = next
                }
                context.addLine(to: previous)
                context.strokePath()
            }
        }
    }
}
