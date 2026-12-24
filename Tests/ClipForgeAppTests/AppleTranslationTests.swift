import AppKit
import ClipForgeCore
import Testing
import SwiftUI
@testable import ClipForgeApp

private struct MissingApplePack: TranslationService {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw AppleTranslationIssue.missing(.init(source: .en, target: .zhHans))
    }
}

struct AppleTranslationTests {
    @Test func sameLanguageIsRejectedBeforeAskingForPacks() throws {
        for (text, language) in [("请在下一次练习开始之前关闭窗口。", TranslationLanguage.zhHans),
                                 ("Please close this window before you continue.", .en),
                                 ("使用 Luma 截图并复制到剪贴板。", .zhHans)] {
            let pair = AppleLanguagePair(source: language, target: language)
            #expect(throws: AppleTranslationIssue.sameLanguage(pair)) {
                try AppleLanguagePair.resolve(.init(sourceText: text, targetLanguage: language.rawValue))
            }
        }
    }

    @Test func mixedCaptionsUseTheLanguageThatNeedsTranslation() throws {
        let text = "请先阅读以下中文说明，确认所有选项均已保存后继续操作。\nSave changes"
        let toChinese = try AppleLanguagePair.resolve(.init(sourceText: text, targetLanguage: "zh-Hans"))
        #expect(toChinese.source == .en)
        let single = try AppleLanguagePair.resolve(.init(sourceText: "中文界面说明\nSettings", targetLanguage: "zh-Hans"))
        #expect(single.source == .en)
        let toEnglish = try AppleLanguagePair.resolve(.init(
            sourceText: "This is the label of the button in the screenshot. 保存修改", targetLanguage: "en"))
        #expect(toEnglish.source == .zhHans)
        let manual = try AppleLanguagePair.resolve(.init(sourceText: text, sourceLanguage: "ja", targetLanguage: "zh-Hans"))
        #expect(manual.source == .ja)
    }

    @Test func sameManualLanguagesOverrideAutomaticDetection() {
        let pair = AppleLanguagePair(source: .ja, target: .ja)
        #expect(throws: AppleTranslationIssue.sameLanguage(pair)) {
            try AppleLanguagePair.resolve(.init(sourceText: "Any text", sourceLanguage: "ja", targetLanguage: "ja"))
        }
        #expect(throws: TranslationError.self) {
            try AppleLanguagePair.resolve(.init(sourceText: "123 ...", targetLanguage: "en"))
        }
    }

    @Test func samplesUseTheSelectedPair() {
        for target in TranslationLanguage.targetLanguages {
            let sample = AppleLanguagePair.sample(source: .auto, target: target)
            #expect(sample.source != .auto && sample.source != target)
            #expect(!sample.sampleText.isEmpty)
            #expect(AppleLanguagePair.sample(source: .fr, target: target).source == .fr)
        }
    }

    @Test @MainActor func identicalLanguagesExplainWhatToChange() async throws {
        guard #available(macOS 26, *) else { return }
        _ = NSApplication.shared
        let suite = "Luma.AppleTranslation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let controller = TranslationResultPanelController(translationDefaults: defaults)
        defer {
            controller.panel?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        #expect(TranslationSettings(provider: .apple, targetLanguage: .zhHans).save(to: defaults))
        controller.showPreparedSource("请点击窗口右上角的按钮保存设置。")
        await controller.translationTask?.value
        #expect(controller.statusMessage.contains("请切换目标语言"))
        #expect(!controller.canCopy)
        #expect(!controller.displayedTranslation.contains("Unable to Translate"))
        controller.setSourceTextForTesting("a new sentence")
        #expect(!controller.statusMessage.contains("请切换目标语言"))
    }

    @Test @MainActor func packPromptFitsAndIsRemovedWhenEditing() async throws {
        guard #available(macOS 26, *) else { return }
        _ = NSApplication.shared
        let suite = "Luma.MissingPack.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let controller = TranslationResultPanelController(translationService: MissingApplePack(), translationDefaults: defaults)
        defer {
            controller.panel?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        #expect(TranslationSettings(provider: .apple, targetLanguage: .zhHans).save(to: defaults))
        controller.showPreparedSource("Please save this screenshot.")
        await controller.translationTask?.value
        let panel = try #require(controller.panel)
        panel.setFrame(NSRect(origin: panel.frame.origin, size: panel.minSize), display: true)
        panel.layoutIfNeeded()
        let content = try #require(panel.contentView)
        func packView(_ view: NSView) -> NSView? {
            if view is NSHostingView<AppleLanguagePackView> { return view }
            for child in view.subviews {
                if let pack = packView(child) { return pack }
            }
            return nil
        }
        let host = try #require(packView(content))
        #expect(!host.isHiddenOrHasHiddenAncestor)
        #expect(content.bounds.contains(host.convert(host.bounds, to: content)))
        #expect(!controller.canCopy && controller.translatedText.isEmpty)
        controller.setSourceTextForTesting("New text")
        #expect(packView(content) == nil)
        #expect(!controller.displayedTranslation.contains("语言包"))
    }
}
