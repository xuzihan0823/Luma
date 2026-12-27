import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import LumaCore

enum RedactionRendererError: Error, LocalizedError {
    case invalidImage
    case unableToCreateOutput
    case incompleteRedaction

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return L10n.text("无法读取截图图像。")
        case .unableToCreateOutput:
            return L10n.text("无法生成模糊后的 PNG。")
        case .incompleteRedaction:
            return L10n.text("未能应用全部遮蔽，已停止导出。请检查遮蔽区域后重试。")
        }
    }
}

final class RedactionRenderer {
    @MainActor static let shared = RedactionRenderer()

    private let context: CIContext
    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let safeTextureLimit = 8192

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: true,
                .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            ])
        } else {
            context = CIContext(options: [
                .useSoftwareRenderer: true,
                .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            ])
        }
    }

    func releaseCaches() {
        context.clearCaches()
    }

    /// Creates a downsampled CGImage suitable for smooth 60fps interactive preview.
    func makePreviewBaseImage(from cgImage: CGImage, maxEdge: Int = 2048) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        let longest = max(width, height)
        guard longest > maxEdge, longest > 0 else { return cgImage }

        let scale = Double(maxEdge) / Double(longest)
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: cgImage.colorSpace ?? sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cgImage
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return ctx.makeImage() ?? cgImage
    }

    /// Renders an interactive preview NSImage using grouped mask compositing.
    func renderPreview(
        baseImage: CGImage,
        items: [RedactionItem],
        logicalSize: CGSize
    ) -> NSImage? {
        guard let outputCG = try? render(image: baseImage, items: items) else { return nil }
        let targetSize = (logicalSize.width > 0 && logicalSize.height > 0)
            ? logicalSize
            : CGSize(width: outputCG.width, height: outputCG.height)
        return NSImage(cgImage: outputCG, size: targetSize)
    }

    /// Compose in document order. Only the final rasterization is split into tiles.
    func render(image: CGImage, items: [RedactionItem]) throws -> CGImage {
        guard !items.isEmpty else { return image }
        let current = try composite(image: image, items: items)
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if image.width > safeTextureLimit || image.height > safeTextureLimit {
            return try renderLarge(composite: current, width: image.width, height: image.height)
        }
        guard let result = context.createCGImage(current, from: extent) else {
            throw RedactionRendererError.invalidImage
        }
        return result
    }

    /// Use the same full-image filter coordinates for every viewport, including
    /// pixelation centers and blur samples that fall outside the visible area.
    func render(image: CGImage, items: [RedactionItem], region: CGRect) throws -> CGImage {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard !region.isEmpty, region == region.integral, bounds.contains(region) else {
            throw RedactionRendererError.invalidImage
        }
        let graph = try composite(image: image, items: items)
        let tile = CGRect(x: region.minX, y: bounds.height - region.maxY,
                          width: region.width, height: region.height)
        guard let result = context.createCGImage(graph, from: tile, format: .RGBA8,
                                                 colorSpace: sRGBColorSpace, deferred: false) else {
            throw RedactionRendererError.incompleteRedaction
        }
        return result
    }

    private func composite(image: CGImage, items: [RedactionItem]) throws -> CIImage {
        guard image.width > 0, image.height > 0 else {
            throw RedactionRendererError.invalidImage
        }
        guard !items.isEmpty else { return CIImage(cgImage: image) }
        guard image.height <= LongCaptureLimits.heightLimit(width: image.width) else {
            throw CaptureError.unavailable(L10n.text("图片超出安全渲染大小，请分段截图后再编辑。"))
        }

        let imageSize = CGSize(width: image.width, height: image.height)
        let extent = CGRect(origin: .zero, size: imageSize)
        let referenceSpan = filterReferenceSpan(for: imageSize)
        for item in items {
            guard let bounds = topLeftPixelBounds(for: item.geometry, imageSize: imageSize),
                  !bounds.intersection(extent).isEmpty, item.intensity.isFinite else {
                throw RedactionRendererError.incompleteRedaction
            }
            if case let .stroke(points, width) = item.geometry {
                guard width.isFinite, width > 0, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
                    throw RedactionRendererError.incompleteRedaction
                }
            }
        }
        var current = CIImage(cgImage: image)

        for batch in groupedBatches(items) {
            try Task.checkCancellation()
            guard let mask = makeMaskCIImage(for: batch, canvasSize: imageSize) else {
                throw RedactionRendererError.incompleteRedaction
            }
            let filtered: CIImage
            if case .solid(.autoBackground) = batch[0].style {
                let color = sampleSurroundingColor(in: current, item: batch[0], imageSize: imageSize)
                filtered = CIImage(color: color).cropped(to: extent)
            } else {
                filtered = try makeFilteredImage(
                    from: current,
                    extent: extent,
                    style: batch[0].style,
                    intensity: batch[0].intensity,
                    referenceSpan: referenceSpan
                )
            }
            let blend = CIFilter.blendWithMask()
            blend.inputImage = filtered
            blend.backgroundImage = current
            blend.maskImage = mask
            guard let output = blend.outputImage else { throw RedactionRendererError.incompleteRedaction }
            current = output.cropped(to: extent)
        }

        return current
    }

    /// The original is borrowed. A derivative belongs to this operation until the store copies it.
    @MainActor static func withExportedAsset(
        _ asset: CaptureAsset, document: RedactionDocument,
        perform: @MainActor (CaptureAsset) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard !document.items.isEmpty else { return try await perform(asset) }
        let rendered = try await ExportWorker.shared.render(asset, document: document)
        defer {
            if let url = rendered.fileURL { try? FileManager.default.removeItem(at: url) }
        }
        try Task.checkCancellation()
        try await perform(rendered)
    }

    private actor ExportWorker {
        static let shared = ExportWorker()
        private let renderer = RedactionRenderer()

        func render(_ asset: CaptureAsset, document: RedactionDocument) throws -> CaptureAsset {
            try Task.checkCancellation()
            defer { renderer.releaseCaches() }
            return try renderer.render(asset: asset, document: document)
        }
    }

    /// Renders a redacted derivative PNG file without overwriting the source asset.
    func render(
        asset: CaptureAsset,
        document: RedactionDocument,
        outputDirectory: URL? = nil
    ) throws -> CaptureAsset {
        guard let inputURL = asset.fileURL,
              let source = CGImageSourceCreateWithURL(inputURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw RedactionRendererError.invalidImage
        }

        let directory = outputDirectory ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let url = directory.appendingPathComponent("redacted-\(UUID().uuidString).png")
        if max(image.width, image.height) > safeTextureLimit {
            let graph = try composite(image: image, items: document.items)
            try StreamingPNG.write(to: url, width: image.width, height: image.height, space: sRGBColorSpace) { strip, rows in
                let bottom = image.height - rows.upperBound
                for x in stride(from: 0, to: image.width, by: 2048) {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let tile = CGRect(x: x, y: bottom, width: min(2048, image.width - x), height: rows.count)
                        guard let part = context.createCGImage(graph, from: tile, format: .RGBA8,
                                                               colorSpace: sRGBColorSpace, deferred: false) else {
                            throw RedactionRendererError.incompleteRedaction
                        }
                        strip.draw(part, in: CGRect(x: x, y: 0, width: part.width, height: part.height))
                    }
                }
            }
        } else {
            let rendered = try render(image: image, items: document.items)
            guard let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil
            ) else { throw RedactionRendererError.unableToCreateOutput }
            CGImageDestinationAddImage(destination, rendered, nil)
            guard CGImageDestinationFinalize(destination) else {
                try? FileManager.default.removeItem(at: url)
                throw RedactionRendererError.unableToCreateOutput
            }
        }

        return CaptureAsset(
            id: UUID(),
            mode: asset.mode,
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: asset.scale,
            colorSpaceName: asset.colorSpaceName,
            fileURL: url,
            redactedFromID: asset.id
        )
    }

    // MARK: - Large Image Tiled Rendering (Protects Ultra-Tall Long Captures)

    private func renderLarge(composite: CIImage, width: Int, height: Int) throws -> CGImage {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RedactionRendererError.invalidImage
        }

        ctx.setBlendMode(.copy)
        let tileSize = 2048
        for y in stride(from: 0, to: height, by: tileSize) {
            for x in stride(from: 0, to: width, by: tileSize) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let tile = CGRect(x: x, y: y, width: min(tileSize, width - x), height: min(tileSize, height - y))
                    guard let result = context.createCGImage(composite, from: tile) else {
                        throw RedactionRendererError.incompleteRedaction
                    }
                    ctx.draw(result, in: tile)
                }
            }
        }

        guard let result = ctx.makeImage() else {
            throw RedactionRendererError.invalidImage
        }
        return result
    }

    // MARK: - Batching & Filters

    private func groupedBatches(_ items: [RedactionItem]) -> [[RedactionItem]] {
        var batches: [[RedactionItem]] = []
        for item in items {
            if case .solid(.autoBackground) = item.style {
                batches.append([item])
                continue
            }
            if let last = batches.last?.first, last.style == item.style, last.intensity == item.intensity {
                batches[batches.count - 1].append(item)
            } else {
                batches.append([item])
            }
        }
        return batches
    }

    private func filterReferenceSpan(for imageSize: CGSize) -> CGFloat {
        let shortEdge = min(imageSize.width, imageSize.height)
        let longEdge = max(imageSize.width, imageSize.height)
        // Avoid tiny filters on very thin strips while keeping tall long-captures anchored to width.
        return max(320, min(shortEdge * 1.4, min(longEdge, 2800)))
    }

    private func pixelateScale(intensity: Double, referenceSpan: CGFloat) -> Float {
        let base = max(6.0, referenceSpan * 0.008)
        let range = max(18.0, referenceSpan * 0.042)
        return Float(base + intensity * range)
    }

    private func gaussianRadius(intensity: Double, referenceSpan: CGFloat) -> Float {
        let base = max(3.0, referenceSpan * 0.004)
        let range = max(18.0, referenceSpan * 0.032)
        return Float(base + intensity * range)
    }

    private func crystallizeRadius(intensity: Double, referenceSpan: CGFloat) -> Float {
        let base = max(6.0, referenceSpan * 0.008)
        let range = max(22.0, referenceSpan * 0.046)
        return Float(base + intensity * range)
    }

    private func makeFilteredImage(
        from source: CIImage,
        extent: CGRect,
        style: RedactionStyle,
        intensity: Double,
        referenceSpan: CGFloat
    ) throws -> CIImage {
        func output(_ filter: CIFilter) throws -> CIImage {
            guard let result = filter.outputImage else { throw RedactionRendererError.incompleteRedaction }
            return result.cropped(to: extent)
        }
        switch style {
        case .pixelate:
            let filter = CIFilter.pixellate()
            filter.inputImage = source.clampedToExtent()
            filter.scale = pixelateScale(intensity: intensity, referenceSpan: referenceSpan)
            filter.center = CGPoint(x: extent.midX, y: extent.midY)
            return try output(filter)

        case .gaussianBlur:
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = source.clampedToExtent()
            filter.radius = gaussianRadius(intensity: intensity, referenceSpan: referenceSpan)
            return try output(filter)

        case .crystallize:
            let filter = CIFilter.crystallize()
            filter.inputImage = source.clampedToExtent()
            filter.radius = crystallizeRadius(intensity: intensity, referenceSpan: referenceSpan)
            filter.center = CGPoint(x: extent.midX, y: extent.midY)
            return try output(filter)

        case let .solid(fill):
            let color: CIColor
            switch fill {
            case .black:
                color = CIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1)
            case .white:
                color = CIColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 1)
            case .gray:
                color = CIColor(red: 0.74, green: 0.75, blue: 0.77, alpha: 1)
            case .autoBackground:
                color = CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
            }
            return CIImage(color: color).cropped(to: extent)
        }
    }

    /// Samples border strips surrounding the redacted bounds using guaranteed RGBA8 readout.
    private func sampleSurroundingColor(
        in source: CIImage,
        item: RedactionItem,
        imageSize: CGSize
    ) -> CIColor {
        let extent = CGRect(origin: .zero, size: imageSize)
        guard let topBounds = topLeftPixelBounds(for: item.geometry, imageSize: imageSize) else {
            return CIColor(red: 0.85, green: 0.85, blue: 0.86, alpha: 1)
        }
        let ciBounds = CGRect(
            x: topBounds.minX,
            y: imageSize.height - topBounds.maxY,
            width: topBounds.width,
            height: topBounds.height
        )
        let ring = max(4, min(20, min(ciBounds.width, ciBounds.height) * 0.25))
        let strips: [CGRect] = [
            CGRect(x: ciBounds.minX, y: ciBounds.maxY, width: ciBounds.width, height: ring),
            CGRect(x: ciBounds.minX, y: ciBounds.minY - ring, width: ciBounds.width, height: ring),
            CGRect(x: ciBounds.minX - ring, y: ciBounds.minY, width: ring, height: ciBounds.height),
            CGRect(x: ciBounds.maxX, y: ciBounds.minY, width: ring, height: ciBounds.height)
        ].map { $0.intersection(extent) }.filter { $0.width >= 1 && $0.height >= 1 }

        var totalR: Double = 0
        var totalG: Double = 0
        var totalB: Double = 0
        var count: Double = 0

        let sampleRects = strips.isEmpty
            ? [ciBounds.insetBy(dx: -ring, dy: -ring).intersection(extent)]
            : strips

        for rect in sampleRects where rect.width >= 1 && rect.height >= 1 {
            if let rgb = averageRGB(in: source, extent: rect) {
                totalR += rgb.r
                totalG += rgb.g
                totalB += rgb.b
                count += 1
            }
        }

        guard count > 0 else {
            return CIColor(red: 0.85, green: 0.85, blue: 0.86, alpha: 1)
        }
        return CIColor(
            red: CGFloat(totalR / count),
            green: CGFloat(totalG / count),
            blue: CGFloat(totalB / count),
            alpha: 1
        )
    }

    private func averageRGB(in source: CIImage, extent: CGRect) -> (r: Double, g: Double, b: Double)? {
        let average = CIFilter.areaAverage()
        average.inputImage = source.clampedToExtent()
        average.setValue(CIVector(cgRect: extent), forKey: kCIInputExtentKey)
        guard let output = average.outputImage else { return nil }

        var rgba = [UInt8](repeating: 0, count: 4)
        context.render(
            output,
            toBitmap: &rgba,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: sRGBColorSpace
        )
        return (Double(rgba[0]) / 255.0, Double(rgba[1]) / 255.0, Double(rgba[2]) / 255.0)
    }

    // MARK: - Mask Rasterization (True Rectangles & Smooth Brush Strokes)

    private func makeMaskCIImage(for items: [RedactionItem], canvasSize: CGSize) -> CIImage? {
        let width = Int(canvasSize.width.rounded())
        let height = Int(canvasSize.height.rounded())
        guard width > 0, height > 0 else { return nil }

        // Fast path for a single axis-aligned rectangle.
        if items.count == 1, case let .rect(rect) = items[0].geometry {
            let ciRect = CGRect(
                x: rect.x * canvasSize.width,
                y: (1 - rect.y - rect.height) * canvasSize.height,
                width: rect.width * canvasSize.width,
                height: rect.height * canvasSize.height
            ).intersection(CGRect(origin: .zero, size: canvasSize))
            guard ciRect.width > 0, ciRect.height > 0 else { return nil }
            let white = CIImage(color: .white).cropped(to: ciRect.integral)
            let black = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: canvasSize))
            return white.composited(over: black)
        }

        // Rasterize only the union of these masks. A small stroke on a long image
        // must not allocate a full-size bitmap for every style in the document.
        let extent = CGRect(origin: .zero, size: canvasSize)
        let bounds = items.reduce(CGRect.null) { result, item in
            result.union(topLeftPixelBounds(for: item.geometry, imageSize: canvasSize) ?? .null)
        }.integral.intersection(extent)
        guard !bounds.isEmpty else { return nil }
        let maskRect = CGRect(x: bounds.minX, y: canvasSize.height - bounds.maxY, width: bounds.width, height: bounds.height)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: Int(bounds.width),
            height: Int(bounds.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.translateBy(x: -maskRect.minX, y: -maskRect.minY)
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(maskRect)

        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        var drewAnything = false
        let minEdge = min(canvasSize.width, canvasSize.height)

        for item in items {
            switch item.geometry {
            case let .rect(rect):
                let ciRect = CGRect(
                    x: rect.x * canvasSize.width,
                    y: (1 - rect.y - rect.height) * canvasSize.height,
                    width: rect.width * canvasSize.width,
                    height: rect.height * canvasSize.height
                )
                guard ciRect.width > 0, ciRect.height > 0 else { return nil }
                ctx.fill(ciRect.integral)
                drewAnything = true

            case let .stroke(points, normalizedWidth):
                guard points.isEmpty == false else { return nil }
                let lineWidth = max(2.0, CGFloat(normalizedWidth) * minEdge)
                if points.count == 1 {
                    let pt = CGPoint(
                        x: points[0].x * canvasSize.width,
                        y: (1 - points[0].y) * canvasSize.height
                    )
                    let dotRect = CGRect(
                        x: pt.x - lineWidth / 2,
                        y: pt.y - lineWidth / 2,
                        width: lineWidth,
                        height: lineWidth
                    )
                    ctx.fillEllipse(in: dotRect)
                    drewAnything = true
                } else {
                    ctx.setLineWidth(lineWidth)
                    ctx.beginPath()
                    let first = CGPoint(
                        x: points[0].x * canvasSize.width,
                        y: (1 - points[0].y) * canvasSize.height
                    )
                    ctx.move(to: first)
                    for index in 1..<points.count {
                        let prev = CGPoint(
                            x: points[index - 1].x * canvasSize.width,
                            y: (1 - points[index - 1].y) * canvasSize.height
                        )
                        let curr = CGPoint(
                            x: points[index].x * canvasSize.width,
                            y: (1 - points[index].y) * canvasSize.height
                        )
                        let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
                        ctx.addQuadCurve(to: mid, control: prev)
                    }
                    if let lastPoint = points.last {
                        let last = CGPoint(
                            x: lastPoint.x * canvasSize.width,
                            y: (1 - lastPoint.y) * canvasSize.height
                        )
                        ctx.addLine(to: last)
                    }
                    ctx.strokePath()
                    drewAnything = true
                }
            }
        }

        guard drewAnything, let maskCG = ctx.makeImage() else { return nil }
        return CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(translationX: maskRect.minX, y: maskRect.minY))
            .composited(over: CIImage(color: .black).cropped(to: extent))
    }

    // MARK: - Geometry Helpers (Top-Left Pixel Space)

    private func topLeftPixelBounds(for geometry: RedactionGeometry, imageSize: CGSize) -> CGRect? {
        switch geometry {
        case let .rect(rect):
            let r = CGRect(
                x: rect.x * imageSize.width,
                y: rect.y * imageSize.height,
                width: rect.width * imageSize.width,
                height: rect.height * imageSize.height
            )
            return r.width > 0 && r.height > 0 ? r : nil

        case let .stroke(points, normalizedWidth):
            guard let first = points.first else { return nil }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for pt in points.dropFirst() {
                minX = min(minX, pt.x)
                maxX = max(maxX, pt.x)
                minY = min(minY, pt.y)
                maxY = max(maxY, pt.y)
            }
            let radius = max(2.0, CGFloat(normalizedWidth) * min(imageSize.width, imageSize.height)) * 0.6
            return CGRect(
                x: minX * imageSize.width - radius,
                y: minY * imageSize.height - radius,
                width: (maxX - minX) * imageSize.width + radius * 2,
                height: (maxY - minY) * imageSize.height + radius * 2
            )
        }
    }

}
