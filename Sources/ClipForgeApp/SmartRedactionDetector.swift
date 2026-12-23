import CoreGraphics
import Foundation
@preconcurrency import Vision
import ClipForgeCore

typealias TopLeftRect = ClipForgeCore.NormalizedRect

struct SmartTextObservation: Sendable, Identifiable {
    let id: UUID
    let text: String
    let bounds: TopLeftRect
    let confidence: Float
    let sensitiveMatches: [SmartSensitiveObservation]
}

struct SmartSensitiveObservation: Sendable, Identifiable {
    let id: UUID
    let text: String
    let category: SensitiveCategory
    let bounds: TopLeftRect
}

struct SmartRedactionDetectionResult: Sendable {
    let textLines: [SmartTextObservation]
    let barcodes: [TopLeftRect]
    let faces: [TopLeftRect]
}

struct SmartRedactionDetector: Sendable {
    private let textDetector = SensitiveTextDetector()

    func detect(image: CGImage) async throws -> SmartRedactionDetectionResult {
        try await withCheckedThrowingContinuation { continuation in
            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = .accurate
            textRequest.recognitionLanguages = ["zh-Hans", "en-US"]
            textRequest.usesLanguageCorrection = true
            let barcodeRequest = VNDetectBarcodesRequest()
            let faceRequest = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([textRequest, barcodeRequest, faceRequest])
                    let lines = (textRequest.results ?? []).compactMap { observation -> SmartTextObservation? in
                        guard let candidate = observation.topCandidates(1).first else { return nil }
                        let lineBounds = TopLeftRect(visionRect: observation.boundingBox).insetBy(x: 1 / Double(max(1, image.width)), y: 1 / Double(max(1, image.height)))
                        let matches = self.textDetector.detect(in: candidate.string).compactMap { match -> SmartSensitiveObservation? in
                            let box = (try? candidate.boundingBox(for: match.range))?.boundingBox ?? observation.boundingBox
                            let expanded = TopLeftRect(visionRect: box).insetBy(x: 1 / Double(max(1, image.width)), y: 1 / Double(max(1, image.height)))
                            return SmartSensitiveObservation(id: UUID(), text: match.matchedText, category: match.category, bounds: expanded)
                        }
                        return SmartTextObservation(id: UUID(), text: candidate.string, bounds: lineBounds, confidence: candidate.confidence, sensitiveMatches: matches)
                    }
                    let barcodes = (barcodeRequest.results ?? []).map { TopLeftRect(visionRect: $0.boundingBox) }
                    let faces = (faceRequest.results ?? []).map { TopLeftRect(visionRect: $0.boundingBox) }
                    continuation.resume(returning: SmartRedactionDetectionResult(textLines: lines, barcodes: barcodes, faces: faces))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
