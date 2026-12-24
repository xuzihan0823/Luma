import ClipForgeCore
import Foundation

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
