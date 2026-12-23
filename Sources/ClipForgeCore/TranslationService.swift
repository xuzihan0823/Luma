import Foundation

public struct TranslationRequest: Equatable, Sendable {
    public let sourceText: String
    public let sourceLanguage: String?
    public let targetLanguage: String

    public init(
        sourceText: String,
        sourceLanguage: String? = nil,
        targetLanguage: String
    ) {
        self.sourceText = sourceText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }
}

public struct TranslationResult: Equatable, Sendable {
    public let translatedText: String
    public let sourceLanguage: String?
    public let targetLanguage: String

    public init(
        translatedText: String,
        sourceLanguage: String? = nil,
        targetLanguage: String
    ) {
        self.translatedText = translatedText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }
}

public enum TranslationError: Error, Equatable, LocalizedError, Sendable {
    case emptyInput
    case unavailable
    case cancelled
    case invalidConfiguration(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "没有可翻译的文字。"
        case .unavailable:
            return "当前设备无法使用系统翻译。"
        case .cancelled:
            return "翻译已取消。"
        case let .invalidConfiguration(message):
            return message
        case let .failed(message):
            return message
        }
    }
}

public protocol TranslationService: Sendable {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult
}

/// Tracks the latest translation request so an older response cannot update the UI.
public struct TranslationRequestSequence: Sendable {
    private var latestRequestID = 0

    public init() {}

    public mutating func begin() -> Int {
        latestRequestID += 1
        return latestRequestID
    }

    public func isCurrent(_ requestID: Int) -> Bool {
        requestID == latestRequestID
    }
}
