import ClipForgeCore
import CoreGraphics
import Foundation
import ImageIO
import os
@preconcurrency import Vision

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
        try await VisionTile.run(on: Self.ocrQueue) { check in
            let image = try Self.loadPreparedImage(at: fileURL)
            return try Self.performRecognition(on: image, checkCancellation: check)
        }
    }

    func recognize(image: CGImage) async throws -> [OCRLine] {
        try await VisionTile.run(on: Self.ocrQueue) { check in
            let prepared = Self.preparedImage(from: image)
            return try Self.performRecognition(on: prepared, checkCancellation: check)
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

    private static func performRecognition(on image: CGImage, checkCancellation: () throws -> Void) throws -> [OCRLine] {
        var result = OCRLineCollector()
        try VisionTile.scan(image, checkCancellation: checkCancellation) { tile, crop in
            let request = makeTextRequest()
            try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
            let observations = request.results ?? []
            let texts = observations.map { $0.topCandidates(1).first?.string ?? "" }
            let code = texts.contains { $0.hasPrefix("def ") || $0.hasPrefix("func ") || $0.hasSuffix("{") }
            let technical = code || texts.contains { $0.contains("://") || $0.contains("@") }
            let retryHan = texts.contains(where: OCRReading.suspicious)
            let han = try retryHan ? reread(crop, languages: ["zh-Hans", "zh-Hant", "en-US"], checkCancellation) : []
            let latin = try technical ? reread(crop, languages: ["en-US"], checkCancellation) : []
            var lines: [OCRLine] = []
            for (index, observation) in observations.enumerated() {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let box = observation.boundingBox
                var text = candidate.string
                if let alternate = matchingText(box, in: han) {
                    text = OCRReading.repairHan(text, alternative: alternate)
                }
                if let alternate = matchingText(box, in: latin) {
                    let continuation = index > 0 && texts[index - 1].contains("://")
                    text = OCRReading.technical(text, alternative: alternate, code: code, urlContinuation: continuation)
                }
                if code && (text.contains("›") || text.contains("‹")) {
                    let ascii = text.replacingOccurrences(of: "›", with: ">").replacingOccurrences(of: "‹", with: "<")
                    if observation.topCandidates(3).contains(where: { $0.string == ascii }) { text = ascii }
                }
                // Vision ranges apply only to the unchanged first reading.
                if !code && text == candidate.string {
                    text = OCRSpacing.restore(candidate, bounds: box, in: crop)
                }
                lines.append(OCRLine(text: text, normalizedBounds: tile.globalBounds(box),
                                     confidence: candidate.confidence, originalText: candidate.string))
            }
            result.append(lines, horizontal: tile.size.width > tile.rect.width)
        }
        return result.lines
    }

    private static func reread(_ image: CGImage, languages: [String],
                               _ check: () throws -> Void) throws -> [VNRecognizedTextObservation] {
        try check()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = languages.count > 1
        request.automaticallyDetectsLanguage = false
        // Missing language assets must not discard a successful first pass.
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return request.results ?? []
        } catch {
            return []
        }
    }

    private static func matchingText(_ box: CGRect, in results: [VNRecognizedTextObservation]) -> String? {
        let match = results.first { other in
            let rect = other.boundingBox
            let shared = box.intersection(rect)
            return !shared.isEmpty && shared.height >= 0.65 * max(box.height, rect.height)
                && shared.width >= 0.75 * max(box.width, rect.width)
        }
        return match?.topCandidates(1).first?.string
    }
}
