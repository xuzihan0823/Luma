import Foundation

public struct OverlapDecision: Equatable, Sendable {
    public let overlapPixels: Int
    public let confidence: Double

    public init(overlapPixels: Int, confidence: Double) {
        self.overlapPixels = overlapPixels
        self.confidence = confidence
    }
}

public protocol LongCaptureEngine: Sendable {
    func findOverlap(previous: Data, current: Data) throws -> OverlapDecision
}

/// Swift baseline used before a Rust backend is justified by profiling.
public struct SwiftOverlapEngine: LongCaptureEngine {
    public init() {}

    public func findOverlap(previous: Data, current: Data) throws -> OverlapDecision {
        guard !previous.isEmpty, !current.isEmpty else {
            throw CaptureError.unavailable(L10n.text("长截图输入为空。"))
        }

        // Placeholder contract. The real baseline will inspect a downsampled luma strip.
        return OverlapDecision(overlapPixels: 0, confidence: 0)
    }
}
