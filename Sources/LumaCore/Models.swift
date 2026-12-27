import Foundation

public enum CaptureMode: String, Codable, Sendable {
    case region
    case display
    case window
    case longCapture
}

public struct CaptureAsset: Codable, Hashable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let mode: CaptureMode
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Double
    public let colorSpaceName: String
    public let fileURL: URL?
    public let thumbnailURL: URL?
    // Both keys are absent in older indexes. A temporary export marks its input
    // without adding its short-lived file to history.
    public let redactedFromID: UUID?
    public internal(set) var hasRedactedExport: Bool?

    public init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        mode: CaptureMode,
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        colorSpaceName: String = "sRGB",
        fileURL: URL? = nil,
        thumbnailURL: URL? = nil,
        redactedFromID: UUID? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.mode = mode
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.colorSpaceName = colorSpaceName
        self.fileURL = fileURL
        self.thumbnailURL = thumbnailURL
        self.redactedFromID = redactedFromID
    }
}

public enum CaptureCommand: Sendable, Equatable {
    case region
    case display
    case window
    case longCapture
}

public enum CaptureSessionState: Equatable, Sendable {
    case idle
    case checkingPermission
    case selecting(CaptureMode)
    case capturing(CaptureMode)
    case processing(CaptureMode)
    case ready(CaptureAsset)
    case failed(String)
}

public enum CaptureError: Error, LocalizedError, Sendable, Equatable {
    case busy
    case cancelled
    case permissionDenied
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .busy:
            return L10n.text("已有一个截图会话正在运行。")
        case .cancelled:
            return L10n.text("截图已取消。")
        case .permissionDenied:
            return L10n.text("需要屏幕录制权限。")
        case let .unavailable(message):
            return message
        }
    }
}
