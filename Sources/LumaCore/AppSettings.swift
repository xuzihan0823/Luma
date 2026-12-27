import Foundation

public struct GeneralSettings: Codable, Equatable, Sendable {
    public var defaultSaveDirectoryPath: String?

    public static let defaults = GeneralSettings()
    public static let userDefaultsKey = "ClipForge.generalSettings"

    public init(defaultSaveDirectoryPath: String? = nil) {
        self.defaultSaveDirectoryPath = Self.normalizedPath(defaultSaveDirectoryPath)
    }

    public static func load(from userDefaults: UserDefaults = .standard) -> GeneralSettings {
        guard let data = userDefaults.data(forKey: userDefaultsKey),
              var decoded = try? JSONDecoder().decode(GeneralSettings.self, from: data) else {
            return .defaults
        }
        decoded.defaultSaveDirectoryPath = normalizedPath(decoded.defaultSaveDirectoryPath)
        return decoded
    }

    @discardableResult
    public func save(to userDefaults: UserDefaults = .standard) -> Bool {
        var copy = self
        copy.defaultSaveDirectoryPath = Self.normalizedPath(defaultSaveDirectoryPath)
        guard let data = try? JSONEncoder().encode(copy) else { return false }
        userDefaults.set(data, forKey: Self.userDefaultsKey)
        return true
    }

    public func resolvedSaveDirectoryURL(fileManager: FileManager = .default) -> URL? {
        guard let path = Self.normalizedPath(defaultSaveDirectoryPath) else { return nil }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }
        return (trimmed as NSString).expandingTildeInPath
    }
}

public enum TranslationProviderKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case apple
    case openAICompatible
    case deepL
    case googleTranslate

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .apple:
            return L10n.text("Apple 系统翻译")
        case .openAICompatible:
            return L10n.text("OpenAI 兼容接口")
        case .deepL:
            return "DeepL"
        case .googleTranslate:
            return "Google Translate"
        }
    }

    public var shortName: String {
        switch self {
        case .apple:
            return L10n.text("Apple 系统")
        case .openAICompatible:
            return L10n.text("OpenAI 兼容")
        case .deepL:
            return "DeepL"
        case .googleTranslate:
            return "Google"
        }
    }

    public var requiresAPIKey: Bool {
        switch self {
        case .apple:
            return false
        case .openAICompatible, .deepL, .googleTranslate:
            return true
        }
    }
}

public enum DeepLEndpointMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto
    case free
    case pro

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return L10n.text("自动识别（:fx 走 Free）")
        case .free:
            return "DeepL Free"
        case .pro:
            return "DeepL Pro"
        }
    }
}

public enum TranslationLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto = "auto"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case fr = "fr"
    case de = "de"
    case es = "es"

    public var id: String { rawValue }

    public static var sourceLanguages: [TranslationLanguage] {
        allCases
    }

    public static var targetLanguages: [TranslationLanguage] {
        allCases.filter { $0 != .auto }
    }

    public var displayName: String {
        switch self {
        case .auto: return L10n.text("自动检测")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        }
    }

    public var promptName: String {
        switch self {
        case .auto: return "Auto-detected"
        case .zhHans: return "Simplified Chinese"
        case .zhHant: return "Traditional Chinese"
        case .en: return "English"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .fr: return "French"
        case .de: return "German"
        case .es: return "Spanish"
        }
    }

    public var requestIdentifier: String? {
        self == .auto ? nil : rawValue
    }

    public var deepLSourceCode: String? {
        switch self {
        case .auto: return nil
        case .zhHans, .zhHant: return "ZH"
        case .en: return "EN"
        case .ja: return "JA"
        case .ko: return "KO"
        case .fr: return "FR"
        case .de: return "DE"
        case .es: return "ES"
        }
    }

    public var deepLTargetCode: String {
        switch self {
        case .auto: return "EN-US"
        case .zhHans: return "ZH-HANS"
        case .zhHant: return "ZH-HANT"
        case .en: return "EN-US"
        case .ja: return "JA"
        case .ko: return "KO"
        case .fr: return "FR"
        case .de: return "DE"
        case .es: return "ES"
        }
    }

    public var googleCode: String? {
        switch self {
        case .auto: return nil
        case .zhHans: return "zh-CN"
        case .zhHant: return "zh-TW"
        case .en: return "en"
        case .ja: return "ja"
        case .ko: return "ko"
        case .fr: return "fr"
        case .de: return "de"
        case .es: return "es"
        }
    }

    public static func fromIdentifier(_ identifier: String?) -> TranslationLanguage? {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.isEmpty == false else {
            return nil
        }
        if let exact = TranslationLanguage(rawValue: raw) {
            return exact
        }
        let lower = raw.lowercased()
        switch lower {
        case "zh", "zh-cn", "zh_cn", "zh-sg", "zh-hans":
            return .zhHans
        case "zh-tw", "zh_tw", "zh-hk", "zh-hant":
            return .zhHant
        case "en", "en-us", "en-gb", "en_us", "en_gb":
            return .en
        case "ja", "ja-jp":
            return .ja
        case "ko", "ko-kr":
            return .ko
        case "fr", "fr-fr":
            return .fr
        case "de", "de-de":
            return .de
        case "es", "es-es":
            return .es
        default:
            return nil
        }
    }
}

/// A keychain account can only be constructed for a validated service. The old
/// unscoped OpenAI account has no known owner, so it is never read or modified.
public struct TranslationKeyAccount: Hashable, Sendable {
    public let name: String

    public init?(settings: TranslationSettings) throws {
        guard settings.provider.requiresAPIKey else { return nil }
        let prefix = "apiKey.\(settings.provider.rawValue)"
        if settings.provider == .openAICompatible {
            let endpoint = try OpenAICompatibleTranslationService.resolveEndpoint(from: settings.openAIBaseURL)
            name = prefix + "." + endpoint.origin.identifier
        } else {
            name = prefix
        }
    }
}

public struct OpenAIModelList: Codable, Equatable, Sendable {
    public private(set) var ids: [String] = []
    public private(set) var selected = ""

    public init() {}

    public mutating func add(_ rawID: String) {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !ids.contains(id) else { return }
        ids.append(id)
        if selected.isEmpty { selected = id }
    }

    public mutating func select(_ id: String) {
        if ids.contains(id) { selected = id }
    }

    public mutating func remove(_ id: String) {
        ids.removeAll { $0 == id }
        if selected == id { selected = ids.first ?? "" }
    }
}

public struct TranslationSettings: Codable, Equatable, Sendable {
    public var provider: TranslationProviderKind
    public var sourceLanguage: TranslationLanguage
    public var targetLanguage: TranslationLanguage
    public var openAIBaseURL: String
    public var openAIModel: String
    // Optional so settings written before model lists remain decodable.
    public var modelLists: [String: OpenAIModelList]?
    public var deepLEndpointMode: DeepLEndpointMode

    public static let defaultOpenAIBaseURL = "https://api.openai.com/v1"
    public static let defaultOpenAIModel = "gpt-4o-mini"
    public static let defaults = TranslationSettings()
    public static let userDefaultsKey = "ClipForge.translationSettings"

    public init(
        provider: TranslationProviderKind = .apple,
        sourceLanguage: TranslationLanguage = .auto,
        targetLanguage: TranslationLanguage = .en,
        openAIBaseURL: String = TranslationSettings.defaultOpenAIBaseURL,
        openAIModel: String = TranslationSettings.defaultOpenAIModel,
        deepLEndpointMode: DeepLEndpointMode = .auto
    ) {
        self.provider = provider
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage == .auto ? .en : targetLanguage
        self.openAIBaseURL = openAIBaseURL
        self.openAIModel = openAIModel
        self.deepLEndpointMode = deepLEndpointMode
    }

    public func sanitized() -> TranslationSettings {
        var copy = self
        if copy.targetLanguage == .auto {
            copy.targetLanguage = .en
        }
        copy.openAIBaseURL = copy.openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.openAIModel = copy.openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    public static func load(from userDefaults: UserDefaults = .standard) -> TranslationSettings {
        guard let data = userDefaults.data(forKey: userDefaultsKey),
              let decoded = try? JSONDecoder().decode(TranslationSettings.self, from: data) else {
            return .defaults
        }
        return decoded.sanitized()
    }

    @discardableResult
    public func save(to userDefaults: UserDefaults = .standard) -> Bool {
        do {
            try save(to: userDefaults, beforeCommit: {})
            return true
        } catch {
            return false
        }
    }

    /// Finish validation and encoding before touching the keychain. Publish
    /// the new provider only after the credential writes have succeeded.
    public func save(to userDefaults: UserDefaults, beforeCommit: () throws -> Void) throws {
        let settings = sanitized()
        _ = try TranslationKeyAccount(settings: settings)
        if settings.provider == .openAICompatible && settings.openAIModel.isEmpty {
            throw TranslationError.invalidConfiguration(L10n.text("请先添加一个翻译模型。"))
        }
        let data = try JSONEncoder().encode(settings)
        try beforeCommit()
        userDefaults.set(data, forKey: Self.userDefaultsKey)
    }
}
