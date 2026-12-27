import Foundation
import os

public enum InterfaceLanguage: String, CaseIterable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"

    public var title: String {
        switch self {
        case .system: L10n.text("跟随系统")
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .english: "English"
        case .japanese: "日本語"
        case .korean: "한국어"
        }
    }

    private static let key = "ClipForge.interfaceLanguage"

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .system
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.key)
    }

    public func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        guard self == .system else { return self }
        for identifier in preferredLanguages {
            let language = Locale.Language(identifier: identifier)
            switch language.languageCode {
            case .chinese: return language.script?.identifier == "Hant" ? .traditionalChinese : .simplifiedChinese
            case .japanese: return .japanese
            case .korean: return .korean
            case .english: return .english
            default: continue
            }
        }
        return .english
    }

    var bundle: Bundle {
        // The signed app ships native .lproj folders. SwiftPM tests use the resource bundle.
        let directory = resolved().rawValue + ".lproj"
        if let url = Bundle.main.resourceURL?.appendingPathComponent(directory),
           let bundle = Bundle(url: url) { return bundle }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.resourceURL?.appendingPathComponent("Localization/" + directory),
           let bundle = Bundle(url: url) { return bundle }
        #endif
        return .main
    }
}

public enum L10n {
    // Capture and translation errors can be created off the main thread.
    private static let activeBundle = OSAllocatedUnfairLock(initialState: InterfaceLanguage.simplifiedChinese.bundle)

    public static func use(_ language: InterfaceLanguage) {
        let bundle = language.bundle
        activeBundle.withLock { $0 = bundle }
    }

    public static func text(_ value: String.LocalizationValue) -> String {
        String(localized: value, bundle: activeBundle.withLock { $0 })
    }
}
