import LumaCore
import CoreGraphics
import CShotStitch
import Darwin
import Foundation

/// A canvas identifies the last frame accepted by the UI. The native session
/// keeps one undo point until the next call confirms which frame was accepted.
struct LongCaptureProcessor: Sendable {
    struct Canvas: Sendable {
        fileprivate let session: StitchSession
        fileprivate let generation: UInt64
        let width: Int
        let height: Int
        let scale: Double
        let position: Int
        let frameLength: Int
        let maxLength: Int
        let horizontal: Bool
        fileprivate let pendingFrame: CGImage?
        fileprivate let confirmedEnd: Bool
        let previewPending: Bool

        var length: Int { horizontal ? width : height }
        var lengthMultiplier: Double { Double(length) / Double(frameLength) }
        var viewport: (start: Double, end: Double) {
            let start = min(max(0, position), length - frameLength)
            return (Double(start) / Double(length), Double(start + frameLength) / Double(length))
        }
    }

    enum Motion: Equatable {
        case unchanged, moved, noMatch, limitReached
    }

    struct Update: Sendable {
        let canvas: Canvas
        let motion: Motion
        let preview: CGImage?
        let prepended: Bool
    }

    static func isBGRA(_ image: CGImage) -> Bool {
        image.bitsPerComponent == 8 && image.bitsPerPixel == 32 &&
        image.alphaInfo == .premultipliedFirst &&
        image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
    }

    func begin(image: CGImage, scale: Double, horizontal: Bool = false) async throws -> Update {
        try Task.checkCancellation()
        let session = try StitchSession(image: image, scale: scale, horizontal: horizontal)
        return try await session.push(image, previous: nil)
    }

    func sample(_ frame: CGImage, previous: Canvas, previewRequested: Bool = true) async throws -> Update {
        try await previous.session.push(frame, previous: previous, previewRequested: previewRequested)
    }

    func preview(_ canvas: Canvas) async throws -> CGImage {
        try await canvas.session.render(canvas, preview: true)
    }

    func seedForAxisChange(_ canvas: Canvas) async throws -> CGImage {
        try await canvas.session.render(canvas, preview: false)
    }

    func finish(_ canvas: Canvas) async throws -> CGImage {
        try await finishForExport(canvas).image()
    }

    func finishForExport(_ canvas: Canvas) async throws -> LongCaptureRaster {
        try await canvas.session.finish(canvas)
    }
}

/// Rust freezes this allocation before publishing it. The handle keeps the bytes
/// alive and the only public access is read-only, including on concurrent exports.
final class LongCaptureRaster: @unchecked Sendable {
    let width: Int
    let height: Int
    let horizontal: Bool
    let colorSpace: CGColorSpace
    private let storage: UnsafePointer<UInt8>
    private let owner: AnyObject

    fileprivate init(width: Int, height: Int, horizontal: Bool, space: CGColorSpace,
                     storage: UnsafePointer<UInt8>, owner: AnyObject) {
        self.width = width
        self.height = height
        self.horizontal = horizontal
        self.colorSpace = space
        self.storage = storage
        self.owner = owner
    }

    func copyRows(_ rows: Range<Int>, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard horizontal, rows.lowerBound >= 0, rows.upperBound <= height,
              buffer.count == rows.count * width * 4,
              luma_transpose_rows(storage, width * height * 4, height, rows.lowerBound,
                                  buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
            throw CaptureError.unavailable(L10n.text("无法生成长截图。"))
        }
    }

    func image() throws -> CGImage {
        try Task.checkCancellation()
        let size = width * height * 4
        let provider: CGDataProvider?
        if horizontal {
            // Only explicit bitmap consumers need a contiguous transposed image.
            var bytes = Data(count: size)
            try bytes.withUnsafeMutableBytes { try copyRows(0..<height, into: $0) }
            provider = CGDataProvider(data: bytes as CFData)
        } else {
            let retained = Unmanaged.passRetained(self)
            provider = CGDataProvider(dataInfo: retained.toOpaque(), data: storage, size: size) { info, _, _ in
                if let info { Unmanaged<LongCaptureRaster>.fromOpaque(info).release() }
            }
            if provider == nil { retained.release() }
        }
        guard let provider, let image = CGImage(width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw CaptureError.unavailable(L10n.text("无法生成长截图。"))
        }
        return image
    }
}

private actor StitchSession {
    private final class Handle {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { luma_stitch_destroy(pointer) }
    }

    private let handle: Handle
    private let width: Int
    private let height: Int
    private let horizontal: Bool
    private let maxLength: Int
    private let scale: Double
    private let colorSpace: CGColorSpace
    private var nextGeneration: UInt64 = 0
    private var previewBytes: CFData?
    private var finalized: (request: UInt64, raster: LongCaptureRaster)?

    init(image: CGImage, scale: Double, horizontal: Bool) throws {
        width = image.width
        height = image.height
        self.horizontal = horizontal
        self.scale = max(1, scale)
        colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // Also enforce the existing downstream PNG and redaction height budget.
        maxLength = LongCaptureLimits.heightLimit(width: horizontal ? height : width)
        guard width > 0, height > 0, height <= LongCaptureLimits.heightLimit(width: width),
              (horizontal ? width : height) <= maxLength else {
            throw CaptureError.unavailable(L10n.text("当前选区超出长截图内存限制，请缩小选区。"))
        }
        guard let pointer = luma_stitch_create(Int32(width), Int32(height), Int32(maxLength), horizontal) else {
            throw CaptureError.unavailable(L10n.text("无法初始化拼接，请扩大滚动选区。"))
        }
        handle = Handle(pointer)
    }

    func push(_ image: CGImage, previous: LongCaptureProcessor.Canvas?, previewRequested: Bool = true) throws -> LongCaptureProcessor.Update {
        try Task.checkCancellation()
        let bgra = LongCaptureProcessor.isBGRA(image)
        let rgba = image.alphaInfo == .premultipliedLast &&
            image.bitmapInfo.intersection(.byteOrderMask) != .byteOrder32Little
        guard image.width == width, image.height == height,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              bgra || rgba,
              let bytes = image.dataProvider?.data, let source = CFDataGetBytePtr(bytes) else {
            throw CaptureError.unavailable(L10n.text("长截图帧无效或尺寸已变化，请重置。"))
        }
        nextGeneration += 1
        var step = LumaStep()
        let ok = luma_stitch_push(handle.pointer, previous?.generation ?? 0, nextGeneration,
                                  source, CFDataGetLength(bytes), image.bytesPerRow, bgra, &step)
        withExtendedLifetime(bytes) {}
        guard ok else { throw CaptureError.unavailable(L10n.text("无法拼接当前画面，请重试或重置。")) }
        try Task.checkCancellation()
        if step.limit, let previous {
            return .init(canvas: previous, motion: .limitReached, preview: nil, prepended: false)
        }
        let position = step.rejected ? previous?.position ?? 0 : Int(step.position)
        let frameLength = horizontal ? width : height
        let length = Int(horizontal ? step.width : step.height)
        let pending = !step.rejected && (position < 0 || position + frameLength > length)
        let dirty = step.changed || previous?.previewPending == true
        let canvas = LongCaptureProcessor.Canvas(
            session: self, generation: nextGeneration, width: Int(step.width), height: Int(step.height),
            scale: scale, position: position, frameLength: frameLength,
            maxLength: maxLength, horizontal: horizontal, pendingFrame: pending ? image : nil,
            confirmedEnd: pending && previous?.pendingFrame != nil && previous?.position == position,
            previewPending: dirty && !previewRequested
        )
        let moved = step.changed || position != previous?.position
        let preview = dirty && previewRequested ? try render(canvas, preview: true) : nil
        return .init(canvas: canvas, motion: step.rejected ? .noMatch : (moved ? .moved : .unchanged),
                     preview: preview, prepended: step.prepended)
    }

    func finish(_ canvas: LongCaptureProcessor.Canvas) throws -> LongCaptureRaster {
        try Task.checkCancellation()
        if let finalized {
            guard finalized.request == canvas.generation else {
                throw CaptureError.unavailable(L10n.text("长截图已完成，无法切换到其他帧。"))
            }
            return finalized.raster
        }
        var selected = canvas
        // A blinking tooltip can keep the signature changing after scrolling
        // stops. Flush a small pending edge only if two actual frames agreed on
        // its position. Never change the live anchor during an active scroll.
        if canvas.confirmedEnd, let last = canvas.pendingFrame {
            let final = try push(last, previous: canvas, previewRequested: false)
            let expected = max(-canvas.position, canvas.position + canvas.frameLength - canvas.length)
            if final.canvas.length == canvas.length + expected && final.prepended == (canvas.position < 0) {
                selected = final.canvas
            }
        }
        try Task.checkCancellation()
        let w = Int32(selected.width), h = Int32(selected.height)
        let bytes = horizontal
            ? luma_stitch_finish_horizontal(handle.pointer, selected.generation, w, h)
            : luma_stitch_finish_vertical(handle.pointer, selected.generation, w, h)
        guard let bytes else { throw CaptureError.unavailable(L10n.text("无法生成长截图。")) }
        let raster = LongCaptureRaster(width: selected.width, height: selected.height, horizontal: horizontal,
                                       space: colorSpace, storage: bytes, owner: handle)
        previewBytes = nil
        finalized = (canvas.generation, raster)
        return raster
    }

    func render(_ canvas: LongCaptureProcessor.Canvas, preview: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let ratio = preview ? min(1, 380 / Double(horizontal ? height : width), 8192 / Double(canvas.length)) : 1
        let w = max(1, Int((Double(canvas.width) * ratio).rounded()))
        let h = max(1, Int((Double(canvas.height) * ratio).rounded()))
        // Every growth step has a different preview size. Let the last reader
        // (the next incremental render or AppKit) return its pages directly.
        let count = w * h * 4
        guard h <= LongCaptureLimits.heightLimit(width: w),
              let base = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              base != MAP_FAILED else {
            throw CaptureError.unavailable(L10n.text("长截图超出当前内存上限。"))
        }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let ok: Bool
        if preview {
            ok = luma_stitch_preview(handle.pointer, canvas.generation, bytes,
                                     count, w, h, previewBytes.flatMap { CFDataGetBytePtr($0) },
                                     previewBytes.map { CFDataGetLength($0) } ?? 0)
        } else {
            ok = luma_stitch_render(handle.pointer, canvas.generation, bytes, count, Int32(w), Int32(h))
        }
        let data = NSData(bytesNoCopy: base, length: count) { address, length in
            munmap(address, length)
        } as CFData
        if preview { previewBytes = ok ? data : nil }
        guard ok, let provider = CGDataProvider(data: data) else {
            throw CaptureError.unavailable(L10n.text("无法生成长截图。"))
        }
        return try makeImage(provider: provider, width: w, height: h, preview: preview)
    }

    private func makeImage(provider: CGDataProvider, width w: Int, height h: Int, preview: Bool) throws -> CGImage {
        guard let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: w * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: preview, intent: .defaultIntent) else {
            throw CaptureError.unavailable(L10n.text("无法生成长截图。"))
        }
        try Task.checkCancellation()
        return image
    }
}
