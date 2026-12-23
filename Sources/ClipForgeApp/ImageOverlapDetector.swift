import AppKit
import ClipForgeCore
import CoreGraphics
import Foundation

enum LongCaptureImageProcessor {
    fileprivate static let previewWidth = 380
    private static let previewHeight = 8192

    static func signature(from image: CGImage) -> LumaFrameSignature? {
        guard let data = image.dataProvider?.data as Data? else { return nil }
        let alphaInfo = CGBitmapInfo(rawValue: image.bitmapInfo.rawValue & CGBitmapInfo.alphaInfoMask.rawValue)
        let byteOrder = CGBitmapInfo(rawValue: image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
        let isBGRA = byteOrder == .byteOrder32Little
            && (alphaInfo == CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                || alphaInfo == CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        return LumaFrameSignature.fromPixelBuffer(
            data: data,
            width: image.width,
            height: image.height,
            bytesPerRow: image.bytesPerRow,
            isBGRA: isBGRA
        )
    }

    /// Crops a vertical band `[startY ..< startY + height]` in top-left image pixel coordinates.
    static func cropBand(from image: CGImage, startY: Int, height: Int) -> CGImage? {
        let clampedStart = max(0, min(image.height - 1, startY))
        let clampedHeight = max(0, min(image.height - clampedStart, height))
        guard clampedHeight > 0 else { return nil }
        let rect = CGRect(x: 0, y: clampedStart, width: image.width, height: clampedHeight)
        guard let cropped = image.cropping(to: rect) else { return nil }
        return materialize(cropped)
    }

    /// Downsamples a slice for fast live thumbnail composition in the side preview panel.
    static func makePreviewSlice(from image: CGImage, maxWidth: Int = previewWidth) -> CGImage {
        guard image.width > maxWidth, image.width > 0, image.height > 0 else {
            return image
        }
        let scale = Double(maxWidth) / Double(image.width)
        let targetWidth = max(1, maxWidth)
        let targetHeight = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = makeRGBAContext(width: targetWidth, height: targetHeight) else {
            return image
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? image
    }

    private static func dimensions(of slices: [CGImage]) throws -> (width: Int, height: Int) {
        guard let first = slices.first else {
            throw CaptureError.unavailable("没有采集到长截图内容。")
        }
        let width = first.width
        var height = 0
        for image in slices {
            guard width > 0, image.width == width, image.height > 0, image.height <= Int.max - height else {
                throw CaptureError.unavailable("长截图帧尺寸发生变化，请重新采集。")
            }
            height += image.height
        }
        return (width, height)
    }

    /// Stitches ordered top-to-bottom horizontal slices into one continuous `CGImage`.
    static func stitch(slices: [CGImage], maxOutputHeight: Int = LongCaptureLimits.maxOutputHeight) throws -> CGImage {
        try Task.checkCancellation()
        let (width, totalHeight) = try dimensions(of: slices)
        let limit = min(maxOutputHeight, LongCaptureLimits.heightLimit(width: width))
        guard totalHeight <= limit else {
            throw CaptureError.unavailable("长截图超出当前宽度的安全上限（\(limit) 像素高），请缩小选区。")
        }
        if slices.count == 1 { return slices[0] }
        guard let context = makeRGBAContext(width: width, height: totalHeight) else {
            throw CaptureError.unavailable("无法创建长截图画布。")
        }

        // CoreGraphics context origin is bottom-left: slice[0] sits at the top.
        var currentY = totalHeight
        for slice in slices {
            try Task.checkCancellation()
            currentY -= slice.height
            context.draw(slice, in: CGRect(x: 0, y: currentY, width: width, height: slice.height))
        }
        guard let result = context.makeImage() else {
            throw CaptureError.unavailable("无法生成长截图。")
        }
        return result
    }

    /// Compose directly into a bounded thumbnail. Cumulative full-size coordinates keep
    /// the viewport aligned even when many short strips shrink to less than one pixel.
    static func makePreview(slices: [CGImage], cachedThumbnails: [CGImage]? = nil) throws -> CGImage {
        try Task.checkCancellation()
        let (width, height) = try dimensions(of: slices)
        let images = cachedThumbnails ?? slices
        let scale = min(1, Double(previewWidth) / Double(width), Double(previewHeight) / Double(height))
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        guard images.count == slices.count,
              let context = makeRGBAContext(width: targetWidth, height: targetHeight) else {
            throw CaptureError.unavailable("无法创建长截图预览。")
        }
        context.interpolationQuality = .medium
        var sourceY = 0
        var previousY = 0
        for (slice, image) in zip(slices, images) {
            try Task.checkCancellation()
            sourceY += slice.height
            let nextY = Int((Double(sourceY) / Double(height) * Double(targetHeight)).rounded())
            guard nextY > previousY else { continue }
            context.draw(image, in: CGRect(x: 0, y: targetHeight - nextY, width: targetWidth, height: nextY - previousY))
            previousY = nextY
        }
        guard let preview = context.makeImage() else {
            throw CaptureError.unavailable("无法生成长截图预览。")
        }
        return preview
    }

    static func makePreviewNSImage(
        topCap: CGImage?,
        bodySlices: [CGImage],
        bottomCap: CGImage?
    ) -> NSImage? {
        var combined: [CGImage] = []
        combined.reserveCapacity(bodySlices.count + 2)
        if let topCap { combined.append(topCap) }
        combined.append(contentsOf: bodySlices)
        if let bottomCap { combined.append(bottomCap) }
        guard let cgImage = try? makePreview(slices: combined) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    static func materialize(_ image: CGImage) -> CGImage? {
        guard let context = makeRGBAContext(width: image.width, height: image.height) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func makeRGBAContext(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0, height <= LongCaptureLimits.heightLimit(width: width) else { return nil }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }
}

/// Heavy operations run serially away from AppKit. Only the controller can commit a
/// returned snapshot, so an interrupted sample cannot change a reset or exported canvas.
actor LongCaptureProcessor {
    fileprivate struct Slice: Sendable {
        let image: CGImage
        let thumbnail: CGImage

        init(_ image: CGImage) {
            self.image = image
            // Avoid retaining nearly a second full canvas on narrow selections.
            self.thumbnail = image.width >= 2 * LongCaptureImageProcessor.previewWidth
                ? LongCaptureImageProcessor.makePreviewSlice(from: image)
                : image
        }
    }

    struct Canvas: Sendable {
        let width: Int
        let scale: Double
        fileprivate(set) var tracker: LongCaptureCanvasTracker
        fileprivate var signature: LumaFrameSignature
        fileprivate var direction = ScrollDirectionHysteresis()
        fileprivate var layout: ScrollSeamLayout?
        fileprivate var top: Slice?
        fileprivate var body: [Slice]
        fileprivate var bottom: Slice?

        fileprivate var slices: [Slice] {
            var result = [Slice]()
            result.reserveCapacity(body.count + 2)
            if let top { result.append(top) }
            result.append(contentsOf: body)
            if let bottom { result.append(bottom) }
            return result
        }
    }

    struct Update: Sendable {
        let canvas: Canvas
        var motion: ScrollMotionMatch = .unchanged
        var action: LongCaptureCanvasTracker.UpdateAction = .none
        var preview: CGImage?
    }

    func begin(image: CGImage, scale: Double) throws -> Update {
        try Task.checkCancellation()
        let limit = LongCaptureLimits.heightLimit(width: image.width)
        guard image.height > 0, image.height <= limit else {
            throw CaptureError.unavailable("当前选区超出长截图内存限制，请缩小选区。")
        }
        guard let signature = LongCaptureImageProcessor.signature(from: image) else {
            throw CaptureError.unavailable("无法读取长截图首帧。")
        }
        let canvas = Canvas(
            width: image.width, scale: max(1, scale),
            tracker: LongCaptureCanvasTracker(frameHeight: image.height, maxTotalHeight: limit),
            signature: signature, body: [Slice(image)]
        )
        return Update(canvas: canvas, preview: try preview(canvas))
    }

    func sample(_ frame: CGImage, previous: Canvas) throws -> Update {
        try Task.checkCancellation()
        guard frame.width == previous.width, frame.height == previous.tracker.frameHeight,
              let signature = LongCaptureImageProcessor.signature(from: frame) else {
            throw CaptureError.unavailable("长截图帧无效或尺寸已变化，请重置。")
        }
        let match = BidirectionalOverlapMatcher().match(
            previous: previous.signature, current: signature,
            constrainedBand: previous.layout.map { $0.activeTop..<$0.activeBottom },
            maxDownwardShift: previous.layout?.maxDownwardSliceHeight,
            maxUpwardShift: previous.layout?.maxUpwardSliceHeight
        )
        try Task.checkCancellation()
        var next = previous
        let motion = next.direction.filter(match)
        let band: Range<Int>
        switch motion {
        case .unchanged, .noMatch:
            return Update(canvas: next, motion: motion)
        case let .scrolledDown(_, _, range), let .scrolledUp(_, _, range):
            band = range
        }

        let action = next.tracker.apply(motion)
        if action == .limitReached { return Update(canvas: previous, motion: motion, action: action) }
        next.signature = signature
        if action == .none { return Update(canvas: next, motion: motion) }

        // On the first expansion split off the fixed header and footer. Subsequent
        // updates replace only the cap at the growing edge, plus one interior strip.
        let layout = previous.layout ?? ScrollSeamLayout(
            frameHeight: frame.height, activeTop: band.lowerBound, activeBottom: band.upperBound
        )
        if previous.layout == nil {
            let initial = previous.body[0].image
            next.body = [try crop(initial, rows: layout.topSeamY..<layout.bottomSeamY)]
            next.layout = layout
        }
        switch action {
        case let .appendBottom(height):
            guard height <= layout.maxDownwardSliceHeight else { return Update(canvas: previous, motion: .noMatch) }
            if previous.layout == nil, layout.topSeamY > 0 {
                next.top = try crop(previous.body[0].image, rows: 0..<layout.topSeamY)
            }
            next.body.append(try crop(frame, rows: (layout.bottomSeamY - height)..<layout.bottomSeamY))
            if layout.bottomSeamY < frame.height {
                next.bottom = try crop(frame, rows: layout.bottomSeamY..<frame.height)
            }
        case let .prependTop(height):
            guard height <= layout.maxUpwardSliceHeight else { return Update(canvas: previous, motion: .noMatch) }
            if previous.layout == nil, layout.bottomSeamY < frame.height {
                next.bottom = try crop(previous.body[0].image, rows: layout.bottomSeamY..<frame.height)
            }
            next.body.insert(try crop(frame, rows: layout.topSeamY..<(layout.topSeamY + height)), at: 0)
            if layout.topSeamY > 0 { next.top = try crop(frame, rows: 0..<layout.topSeamY) }
        case .none, .limitReached:
            break
        }
        return Update(canvas: next, motion: motion, action: action, preview: try preview(next))
    }

    func finish(_ canvas: Canvas) throws -> CGImage {
        try LongCaptureImageProcessor.stitch(slices: canvas.slices.map(\.image), maxOutputHeight: canvas.tracker.maxTotalHeight)
    }

    private func crop(_ frame: CGImage, rows: Range<Int>) throws -> Slice {
        try Task.checkCancellation()
        guard let image = LongCaptureImageProcessor.cropBand(from: frame, startY: rows.lowerBound, height: rows.count),
              image.height == rows.count else {
            throw CaptureError.unavailable("无法截取长截图拼接区域。")
        }
        return Slice(image)
    }

    private func preview(_ canvas: Canvas) throws -> CGImage {
        let slices = canvas.slices
        return try LongCaptureImageProcessor.makePreview(slices: slices.map(\.image), cachedThumbnails: slices.map(\.thumbnail))
    }
}
