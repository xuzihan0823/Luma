import LumaCore
import CoreGraphics
import CShotStitch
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

    func sample(_ frame: CGImage, previous: Canvas) async throws -> Update {
        try await previous.session.push(frame, previous: previous)
    }

    func seedForAxisChange(_ canvas: Canvas) async throws -> CGImage {
        try await canvas.session.render(canvas, preview: false)
    }

    func finish(_ canvas: Canvas) async throws -> CGImage {
        try await canvas.session.finish(canvas)
    }
}

/// Only this actor calls Rust. A completed vertical CGImage retains the handle
/// for its immutable backing bytes, even after the UI releases the canvas.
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
    private var finalized: (request: UInt64, generation: UInt64, height: Int)?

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
        let canvas = LongCaptureProcessor.Canvas(
            session: self, generation: nextGeneration, width: Int(step.width), height: Int(step.height),
            scale: scale, position: position, frameLength: frameLength,
            maxLength: maxLength, horizontal: horizontal, pendingFrame: pending ? image : nil,
            confirmedEnd: pending && previous?.pendingFrame != nil && previous?.position == position
        )
        let moved = step.changed || position != previous?.position
        let preview = step.changed && previewRequested ? try render(canvas, preview: true) : nil
        return .init(canvas: canvas, motion: step.rejected ? .noMatch : (moved ? .moved : .unchanged),
                     preview: preview, prepended: step.prepended)
    }

    func finish(_ canvas: LongCaptureProcessor.Canvas) throws -> CGImage {
        try Task.checkCancellation()
        if let finalized {
            guard finalized.request == canvas.generation else {
                throw CaptureError.unavailable(L10n.text("长截图已完成，无法切换到其他帧。"))
            }
            return try verticalImage(request: finalized.request, generation: finalized.generation, height: finalized.height)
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
        if horizontal { return try render(selected, preview: false) }
        try Task.checkCancellation()
        return try verticalImage(request: canvas.generation, generation: selected.generation, height: selected.height)
    }

    private func verticalImage(request: UInt64, generation: UInt64, height: Int) throws -> CGImage {
        guard let bytes = luma_stitch_finish_vertical(handle.pointer, generation, Int32(width), Int32(height)) else {
            throw CaptureError.unavailable(L10n.text("无法生成长截图。"))
        }
        // A confirmed pending edge can advance the Rust generation on first finish.
        // Remember both IDs so a retry never pushes that frame twice.
        finalized = (request, generation, height)
        let owner = Unmanaged.passRetained(handle)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes, size: width * height * 4,
                                             releaseData: { info, _, _ in
            if let info { Unmanaged<Handle>.fromOpaque(info).release() }
        }) else {
            owner.release()
            throw CaptureError.unavailable(L10n.text("无法读取长截图像素。"))
        }
        return try makeImage(provider: provider, width: width, height: height, preview: false)
    }

    func render(_ canvas: LongCaptureProcessor.Canvas, preview: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let ratio = preview ? min(1, 380 / Double(horizontal ? height : width), 8192 / Double(canvas.length)) : 1
        let w = max(1, Int((Double(canvas.width) * ratio).rounded()))
        let h = max(1, Int((Double(canvas.height) * ratio).rounded()))
        guard h <= LongCaptureLimits.heightLimit(width: w),
              let data = CFDataCreateMutable(nil, w * h * 4) else {
            throw CaptureError.unavailable(L10n.text("长截图超出当前内存上限。"))
        }
        CFDataSetLength(data, w * h * 4)
        guard luma_stitch_render(handle.pointer, canvas.generation, CFDataGetMutableBytePtr(data),
                                 CFDataGetLength(data), Int32(w), Int32(h)),
              let provider = CGDataProvider(data: data) else {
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
