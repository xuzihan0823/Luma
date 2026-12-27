import LumaCore
import Foundation
import NaturalLanguage
import Translation

struct AppleLanguagePair: Hashable, Sendable {
    let source: TranslationLanguage
    let target: TranslationLanguage

    var title: String { "\(source.displayName) → \(target.displayName)" }
    var sourceLocale: Locale.Language { .init(identifier: source.rawValue) }
    var targetLocale: Locale.Language { .init(identifier: target.rawValue) }

    static func sample(source: TranslationLanguage, target: TranslationLanguage) -> Self {
        let suggested: TranslationLanguage = target == .zhHans || target == .zhHant ? .en : .zhHans
        return Self(source: source == .auto ? suggested : source, target: target)
    }

    var sampleText: String {
        switch source {
        case .zhHans: "请把这张截图保存到桌面。"
        case .zhHant: "請將這張截圖儲存到桌面。"
        case .ja: "このスクリーンショットをデスクトップに保存してください。"
        case .ko: "이 스크린샷을 데스크탑에 저장하세요."
        case .fr: "Veuillez enregistrer cette capture sur le bureau."
        case .de: "Bitte speichern Sie das Bildschirmfoto auf dem Schreibtisch."
        case .es: "Guarda esta captura de pantalla en el escritorio."
        case .en, .auto: "Please save this screenshot to the desktop."
        }
    }

    static func resolve(_ request: TranslationRequest) throws -> Self {
        guard let target = TranslationLanguage(rawValue: request.targetLanguage), target != .auto else {
            throw TranslationError.failed(L10n.text("请选择目标语言。"))
        }
        let source: TranslationLanguage
        if let code = request.sourceLanguage, code != "auto" {
            guard let language = TranslationLanguage(rawValue: code) else {
                throw TranslationError.failed(L10n.text("请选择支持的源语言。"))
            }
            source = language
        } else {
            source = try detect(request.sourceText, target: target)
        }
        let pair = Self(source: source, target: target)
        guard source != target else { throw AppleTranslationIssue.sameLanguage(pair) }
        return pair
    }

    private static func detect(_ text: String, target: TranslationLanguage) throws -> TranslationLanguage {
        guard text.contains(where: \.isLetter) else {
            throw TranslationError.failed(L10n.text("未检测到可翻译的文字。"))
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let language = recognizer.dominantLanguage
        // Do not let a Chinese caption hide an English passage or vice versa.
        // An isolated brand name or key shortcut is not an English passage.
        let hasHan = OCRReading.containsHan(text)
        if hasHan, language != .japanese, language != .korean {
            if target == .zhHans || target == .zhHant {
                let words = text.split { !($0.isASCII && $0.isLetter) }
                let standalone = text.split(whereSeparator: \.isNewline).contains { line in
                    !OCRReading.containsHan(String(line)) && line.contains { $0.isASCII && $0.isLowercase }
                }
                if standalone || (words.count >= 2 && words.contains(where: { $0.count >= 3 })) {
                    let latin = NLLanguageRecognizer()
                    latin.processString(words.joined(separator: " "))
                    return mapped(latin.dominantLanguage) ?? .en
                }
            }
            return language == .traditionalChinese ? .zhHant : .zhHans
        }
        if let source = mapped(language) { return source }
        if text.contains(where: { $0.isASCII && $0.isLetter }) { return .en }
        throw TranslationError.failed(L10n.text("无法识别原文语言，请在翻译设置中指定源语言。"))
    }

    private static func mapped(_ language: NLLanguage?) -> TranslationLanguage? {
        guard let language else { return nil }
        return TranslationLanguage(rawValue: language.rawValue)
    }

    @available(macOS 26.0, *)
    func status() async -> LanguageAvailability.Status {
        guard source != target else { return .unsupported }
        return await LanguageAvailability().status(from: sourceLocale, to: targetLocale)
    }
}

enum AppleTranslationIssue: LocalizedError, Equatable {
    case sameLanguage(AppleLanguagePair)
    case unsupported(AppleLanguagePair)
    case missing(AppleLanguagePair)

    var errorDescription: String? {
        switch self {
        case .sameLanguage(let pair):
            L10n.text("原文和目标语言都是\(pair.target.displayName)，请切换目标语言。")
        case .unsupported(let pair):
            L10n.text("Apple 不支持\(pair.title)，请切换语言或翻译服务。")
        case .missing(let pair):
            L10n.text("\(pair.title) 离线语言包尚未就绪，请先下载。")
        }
    }
}

@available(macOS 26.0, *)
struct AppleTranslationService: TranslationService {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        guard !request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationError.emptyInput
        }
        try Task.checkCancellation()
        let pair = try AppleLanguagePair.resolve(request)
        switch await pair.status() {
        case .installed: break
        case .supported: throw AppleTranslationIssue.missing(pair)
        case .unsupported: throw AppleTranslationIssue.unsupported(pair)
        @unknown default: throw TranslationError.unavailable
        }
        try Task.checkCancellation()
        let session = TranslationSession(installedSource: pair.sourceLocale, target: pair.targetLocale)
        do {
            let response = try await session.translate(request.sourceText)
            try Task.checkCancellation()
            return TranslationResult(translatedText: response.targetText, sourceLanguage: pair.source.rawValue,
                                     targetLanguage: pair.target.rawValue)
        } catch Translation.TranslationError.notInstalled {
            throw AppleTranslationIssue.missing(pair)
        } catch Translation.TranslationError.unsupportedLanguagePairing {
            throw AppleTranslationIssue.unsupported(pair)
        } catch is CancellationError {
            throw TranslationError.cancelled
        } catch {
            throw TranslationError.failed(error.localizedDescription)
        }
    }
}
