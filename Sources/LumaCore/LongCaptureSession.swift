import Foundation

public struct LongCaptureFrameGate: Equatable, Sendable {
    public enum BeginResult: Equatable, Sendable {
        case started
        case busy
        case limitReached
    }

    public let maxFrames: Int
    public private(set) var frameCount: Int
    public private(set) var isCapturing = false

    public init(initialFrameCount: Int = 1, maxFrames: Int = 30) {
        self.maxFrames = max(1, maxFrames)
        self.frameCount = min(max(1, initialFrameCount), self.maxFrames)
    }

    public var canCapture: Bool {
        !isCapturing && frameCount < maxFrames
    }

    public mutating func beginCapture() -> BeginResult {
        guard !isCapturing else { return .busy }
        guard frameCount < maxFrames else { return .limitReached }
        isCapturing = true
        return .started
    }

    public mutating func finishCapture(succeeded: Bool) {
        if succeeded {
            frameCount = min(maxFrames, frameCount + 1)
        }
        isCapturing = false
    }

    public mutating func cancelCapture() {
        isCapturing = false
    }
}
