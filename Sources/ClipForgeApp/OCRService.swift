import CoreGraphics
import Foundation
import ImageIO
import os
@preconcurrency import Vision

struct OCRLine: Sendable, Equatable {
    let text: String
    let normalizedBounds: CGRect
    let confidence: Float
}

enum OCRServiceError: LocalizedError, Equatable {
    case missingFile
    case unreadableImage

    var errorDescription: String? {
        switch self {
        case .missingFile:
            return "截图文件不存在或无法读取。请重新截图。"
        case .unreadableImage:
            return "截图文件不是有效的 PNG 图像。请重新截图。"
        }
    }
}

protocol OCRRecognizing: Sendable {
    func recognize(fileURL: URL) async throws -> [OCRLine]
    func recognize(image: CGImage) async throws -> [OCRLine]
}

struct VisionOCRService: OCRRecognizing {
    static let preferredLanguages = [
        "zh-Hans",
        "zh-Hant",
        "en-US",
        "ja-JP",
        "ko-KR",
        "fr-FR",
        "de-DE",
        "es-ES"
    ]

    /// Downscale oversized screenshots above 6 MP while keeping narrow/long
    /// captures readable (never shrinking the shorter edge below 1400 px).
    static let maxPixelBudget: Int64 = 6_000_000
    static let minProtectedShortEdge = 1400

    private static let ocrQueue = DispatchQueue(label: "com.clipforge.ocr", qos: .userInitiated)
    private static let warmUpState = OSAllocatedUnfairLock(initialState: false)

    static func scaledDimensions(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        let pixels = Int64(width) * Int64(height)
        guard pixels > maxPixelBudget else { return nil }
        let shortEdge = min(width, height)
        guard shortEdge > minProtectedShortEdge else { return nil }

        let areaScale = sqrt(Double(maxPixelBudget) / Double(pixels))
        let minScale = Double(minProtectedShortEdge) / Double(shortEdge)
        let scale = max(areaScale, minScale)
        guard scale < 0.98 else { return nil }

        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        return (targetWidth, targetHeight)
    }

    /// Pre-loads Vision's text recognition model in the background so the first
    /// OCR request avoids cold-start latency.
    static func warmUp() {
        let shouldRun = warmUpState.withLock { started -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldRun else { return }

        ocrQueue.async(qos: .utility) {
            guard let context = CGContext(
                data: nil,
                width: 32,
                height: 16,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let dummyImage = context.makeImage() else {
                return
            }
            let request = makeTextRequest()
            let handler = VNImageRequestHandler(cgImage: dummyImage, options: [:])
            try? handler.perform([request])
        }
    }

    func recognize(fileURL: URL) async throws -> [OCRLine] {
        try await runOnOCRQueue {
            let image = try Self.loadPreparedImage(at: fileURL)
            return try Self.performRecognition(on: image)
        }
    }

    func recognize(image: CGImage) async throws -> [OCRLine] {
        try await runOnOCRQueue {
            let prepared = Self.preparedImage(from: image)
            return try Self.performRecognition(on: prepared)
        }
    }

    private func runOnOCRQueue(_ work: @escaping @Sendable () throws -> [OCRLine]) async throws -> [OCRLine] {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.ocrQueue.async {
                    if cancelled.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let lines = try work()
                        if cancelled.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: lines)
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func loadPreparedImage(at url: URL) throws -> CGImage {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw OCRServiceError.missingFile
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw OCRServiceError.unreadableImage
        }

        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           let target = scaledDimensions(width: width, height: height) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(target.width, target.height)
            ]
            if let downscaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return downscaled
            }
        }

        guard let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRServiceError.unreadableImage
        }
        return preparedImage(from: fullImage)
    }

    static func preparedImage(from image: CGImage) -> CGImage {
        guard let target = scaledDimensions(width: image.width, height: image.height) else {
            return image
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: target.width,
            height: target.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        return context.makeImage() ?? image
    }

    private static func makeTextRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        if let supported = try? request.supportedRecognitionLanguages() {
            let filtered = preferredLanguages.filter { supported.contains($0) }
            if filtered.isEmpty == false {
                request.recognitionLanguages = filtered
            }
        } else {
            request.recognitionLanguages = ["zh-Hans", "en-US"]
        }
        return request
    }

    private static func performRecognition(on image: CGImage) throws -> [OCRLine] {
        let request = makeTextRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        let observations = request.results ?? []
        return observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return OCRLine(
                text: candidate.string,
                normalizedBounds: observation.boundingBox,
                confidence: candidate.confidence
            )
        }
    }
}
