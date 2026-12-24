import ClipForgeCore
import Foundation
import NaturalLanguage
import Translation

struct ConfiguredTranslationService: TranslationService {
    struct OverrideConfiguration: Sendable {
        let settings: TranslationSettings
        /// Nil uses the saved key for this exact settings snapshot.
        let apiKey: String?
    }

    private let overrideConfiguration: OverrideConfiguration?
    private let httpClient: any TranslationHTTPClient
    private let keyStore: any TranslationKeyStore

    init(
        overrideConfiguration: OverrideConfiguration? = nil,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient(),
        keyStore: any TranslationKeyStore = KeychainStore()
    ) {
        self.overrideConfiguration = overrideConfiguration
        self.httpClient = httpClient
        self.keyStore = keyStore
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await resolve().translate(request)
    }

    func translate(_ request: TranslationRequest, onDelta: @escaping TranslationDelta) async throws -> TranslationResult {
        try await resolve().translate(request, onDelta: onDelta)
    }

    private func resolve() throws -> any TranslationService {
        try Task.checkCancellation()
        let settings = overrideConfiguration?.settings.sanitized() ?? TranslationSettings.load()
        let account = try TranslationKeyAccount(settings: settings)
        let apiKey = try overrideConfiguration?.apiKey ?? account.flatMap { try keyStore.loadAPIKey(for: $0) } ?? ""

        let service: any TranslationService
        switch settings.provider {
        case .apple:
            if #available(macOS 26.0, *) {
                service = AppleTranslationService()
            } else {
                service = UnavailableTranslationService()
            }
        case .openAICompatible:
            service = OpenAICompatibleTranslationService(
                configuration: .init(
                    baseURL: settings.openAIBaseURL,
                    apiKey: apiKey,
                    model: settings.openAIModel
                ),
                httpClient: httpClient
            )
        case .deepL:
            service = DeepLTranslationService(
                configuration: .init(
                    apiKey: apiKey,
                    endpointMode: settings.deepLEndpointMode
                ),
                httpClient: httpClient
            )
        case .googleTranslate:
            service = GoogleTranslationService(
                configuration: .init(apiKey: apiKey),
                httpClient: httpClient
            )
        }

        try Task.checkCancellation()
        return service
    }

    static var isAppleTranslationAvailable: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }
}

private struct UnavailableTranslationService: TranslationService {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw TranslationError.unavailable
    }
}

@available(macOS 26.0, *)
struct AppleTranslationService: TranslationService {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw TranslationError.emptyInput
        }

        let resolvedSource = request.sourceLanguage ?? Self.detectSourceLanguage(
            for: request.sourceText,
            targetLanguage: request.targetLanguage
        )

        let session = TranslationSession(
            installedSource: Locale.Language(identifier: resolvedSource),
            target: Locale.Language(identifier: request.targetLanguage)
        )
        do {
            let response = try await session.translate(request.sourceText)
            return TranslationResult(
                translatedText: response.targetText,
                sourceLanguage: resolvedSource,
                targetLanguage: request.targetLanguage
            )
        } catch Translation.TranslationError.notInstalled {
            throw TranslationError.failed("请到「系统设置 → 通用 → 语言与地区 → 翻译语言」下载所需语言包，或切换翻译服务。")
        } catch is CancellationError {
            throw TranslationError.cancelled
        } catch {
            throw TranslationError.failed(error.localizedDescription)
        }
    }

    private static func detectSourceLanguage(for text: String, targetLanguage: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage {
            switch dominant {
            case .simplifiedChinese: return "zh-Hans"
            case .traditionalChinese: return "zh-Hant"
            case .english: return "en"
            case .japanese: return "ja"
            case .korean: return "ko"
            case .french: return "fr"
            case .german: return "de"
            case .spanish: return "es"
            default: break
            }
        }
        return targetLanguage.lowercased().hasPrefix("zh") ? "en" : "zh-Hans"
    }
}
