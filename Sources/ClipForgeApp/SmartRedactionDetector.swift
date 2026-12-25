import CoreGraphics
import Foundation
@preconcurrency import Vision
import ClipForgeCore

typealias TopLeftRect = ClipForgeCore.NormalizedRect

struct SmartTextObservation: Sendable, Codable, Identifiable {
    let id: UUID
    let text: String
    let bounds: TopLeftRect
    let confidence: Float
    let sensitiveMatches: [SmartSensitiveObservation]
}

struct SmartSensitiveObservation: Sendable, Codable, Identifiable {
    let id: UUID
    let text: String
    let category: SensitiveCategory
    let bounds: TopLeftRect
}

struct SmartRedactionDetectionResult: Sendable, Codable {
    let textLines: [SmartTextObservation]
    let barcodes: [TopLeftRect]
    let faces: [TopLeftRect]
}

struct SmartRedactionDetector: Sendable {
    private let textDetector = SensitiveTextDetector()

    func detect(image: CGImage, fileURL: URL? = nil) async throws -> SmartRedactionDetectionResult {
        if let fileURL, VisionOCRService.workersEnabled {
            let request = VisionWorker.Request.detect(fileURL, cold: !VisionOCRService.modelsVerified)
            if case let .targets(result) = try? await VisionWorker.redaction.exchange(request) {
                return result
            }
            try Task.checkCancellation()
        }
        return try await VisionTile.run(on: .global(qos: .userInitiated)) { check in
            try scan(image: image, check: check)
        }
    }

    func scan(image: CGImage, cold: Bool = false, check: () throws -> Void) throws -> SmartRedactionDetectionResult {
        var lines = VisionTileResults<SmartTextObservation>()
        var barcodes = VisionTileResults<TopLeftRect>()
        var faces = VisionTileResults<TopLeftRect>()
        try VisionTile.scan(image, checkCancellation: check) { tile, crop in
            let textRequest = VNRecognizeTextRequest()
            // Apply the same cold-start protection as text extraction. Keep
            // accurate Chinese/English, face and barcode detection enabled.
            if cold { textRequest.revision = VNRecognizeTextRequestRevision2 }
            textRequest.recognitionLevel = .accurate
            textRequest.recognitionLanguages = ["zh-Hans", "en-US"]
            textRequest.usesLanguageCorrection = true
            let barcodeRequest = VNDetectBarcodesRequest()
            let faceRequest = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage: crop, options: [:]).perform([textRequest, barcodeRequest, faceRequest])

            func bounds(_ box: CGRect) -> TopLeftRect {
                TopLeftRect(visionRect: tile.globalBounds(box))
            }
            func padded(_ box: CGRect) -> TopLeftRect {
                bounds(box).insetBy(x: 1 / tile.size.width, y: 1 / tile.size.height)
            }
            let text = (textRequest.results ?? []).compactMap { observation -> SmartTextObservation? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let matches = self.textDetector.detect(in: candidate.string).map { match in
                    let box = (try? candidate.boundingBox(for: match.range))?.boundingBox ?? observation.boundingBox
                    return SmartSensitiveObservation(id: UUID(), text: match.matchedText,
                                                     category: match.category, bounds: padded(box))
                }
                return SmartTextObservation(id: UUID(), text: candidate.string, bounds: padded(observation.boundingBox),
                                            confidence: candidate.confidence, sensitiveMatches: matches)
            }
            lines.append(text, bounds: \.bounds.cgRect) {
                ($0.sensitiveMatches.count, $0.text.count, $0.confidence) >
                ($1.sensitiveMatches.count, $1.text.count, $1.confidence)
            }
            barcodes.append((barcodeRequest.results ?? []).map { bounds($0.boundingBox) }, bounds: \.cgRect)
            faces.append((faceRequest.results ?? []).map { bounds($0.boundingBox) }, bounds: \.cgRect)
        }
        return SmartRedactionDetectionResult(textLines: lines.values, barcodes: barcodes.values, faces: faces.values)
    }
}
