import Foundation
import Testing
@testable import LumaCore

struct InterfaceLanguageTests {
    @Test func resolvesSystemPreferencesInOrder() {
        for (languages, expected) in [
            (["zh-CN"], InterfaceLanguage.simplifiedChinese),
            (["zh-Hant"], .traditionalChinese),
            (["zh-HK"], .traditionalChinese),
            (["zh-TW"], .traditionalChinese),
            (["zh-Hans-TW"], .simplifiedChinese),
            (["fr", "ja-JP", "zh-CN"], .japanese),
            (["ko-KR"], .korean),
            (["en-GB", "ko"], .english),
            (["fr"], .english),
            ([], .english)
        ] {
            #expect(InterfaceLanguage.system.resolved(preferredLanguages: languages) == expected)
            #expect(InterfaceLanguage.japanese.resolved(preferredLanguages: languages) == .japanese)
        }
    }

    @Test func languageIsIndependentOfSaveDirectoryAndTranslation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(InterfaceLanguage.load(from: defaults) == .system)
        defaults.set("unknown", forKey: "ClipForge.interfaceLanguage")
        #expect(InterfaceLanguage.load(from: defaults) == .system)
        let translation = TranslationSettings(sourceLanguage: .en, targetLanguage: .ko)
        #expect(translation.save(to: defaults))
        for language in InterfaceLanguage.allCases {
            language.save(to: defaults)
            #expect(GeneralSettings(defaultSaveDirectoryPath: "/tmp").save(to: defaults))
            #expect(InterfaceLanguage.load(from: defaults) == language)
            #expect(TranslationSettings.load(from: defaults) == translation)
        }
    }

    @Test func translationsHaveMatchingKeysAndArguments() throws {
        func strings(_ language: InterfaceLanguage) throws -> [String: String] {
            let url = try #require(language.bundle.url(forResource: "Localizable", withExtension: "strings"))
            return try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
        }
        let english = try strings(.english)
        #expect(english.count > 600)
        let pattern = /%(?:lld|@)/
        for language in InterfaceLanguage.allCases where language != .system && language != .simplifiedChinese {
            let localized = try strings(language)
            #expect(Set(localized.keys) == Set(english.keys))
            for (key, value) in localized {
                #expect(!value.isEmpty)
                #expect(key.matches(of: pattern).map(\.output) == value.matches(of: pattern).map(\.output))
            }
        }
    }
}
