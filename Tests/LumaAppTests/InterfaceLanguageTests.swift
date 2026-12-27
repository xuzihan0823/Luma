import AppKit
import LumaCore
import Testing
@testable import LumaApp

@MainActor
struct InterfaceLanguageUITests {
    @Test func switchLanguageInGeneralSettings() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            L10n.use(.simplifiedChinese)
            defaults.removePersistentDomain(forName: suite)
        }
        let model = SettingsViewModel(hotKeyManager: GlobalHotKeyManager(),
                                      languageDefaults: defaults, translationDefaults: defaults)
        let controller = SettingsWindowController(viewModel: model)
        let window = controller.prepareWindow(tab: .general, above: nil)
        defer { window.close() }
        model.targetLanguage = .fr
        var changes = 0
        controller.onInterfaceLanguageChanged = { changes += 1 }
        for (language, general, settings, menuItem, days) in [
            (InterfaceLanguage.english, "General", "Luma Settings", "Settings…", "7 days"),
            (.japanese, "一般", "Luma 設定", "設定…", "7日"),
            (.korean, "일반", "Luma 설정", "설정…", "7일"),
            (.traditionalChinese, "一般", "Luma 設定", "設定…", "7 天"),
            (.simplifiedChinese, "通用", "Luma 设置", "设置…", "7 天")
        ] {
            model.selectInterfaceLanguage(language)
            model.selectInterfaceLanguage(language)
            #expect(model.selectedTab == .general)
            #expect(SettingsTab.general.title == general)
            #expect(window.title == settings)
            #expect(LumaAppDelegate().makeMenu().item(withTitle: menuItem)?.keyEquivalent == ",")
            #expect(HistoryRetention.label(7) == days)
            #expect(InterfaceLanguage.load(from: defaults) == language)
            #expect(model.targetLanguage == .fr)
            #expect(RecordingSound.mic.rawValue == "麦克风")
        }
        #expect(changes == 5)
    }
}
