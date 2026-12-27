import LumaCore
import AppKit
import SwiftUI
import Translation

/// Shared by Settings and the AppKit translation panel. Only a button press
/// creates a download-capable session. This view never receives the source text.
@available(macOS 26.0, *)
struct AppleLanguagePackView: View {
    let pair: AppleLanguagePair
    @State private var status: LanguageAvailability.Status?
    @State private var configuration: TranslationSession.Configuration?
    @State private var refresh = UUID()
    @State private var waiting = false
    @State private var failed = false

    var body: some View {
        HStack(spacing: 8) {
            if pair.source == pair.target {
                Text(AppleTranslationIssue.sameLanguage(pair).localizedDescription)
                    .foregroundStyle(.orange)
            } else {
                switch status {
                case .installed:
                    Label(L10n.text("\(pair.title) 已就绪"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .unsupported:
                    Text(AppleTranslationIssue.unsupported(pair).localizedDescription)
                        .foregroundStyle(.orange)
                case .supported:
                    Text("\(pair.title) · \(detail)")
                    Spacer(minLength: 0)
                    Button(L10n.text("下载语言包…")) {
                        failed = false
                        configuration = .init(source: pair.sourceLocale, target: pair.targetLocale)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .disabled(configuration != nil)
                    .help(L10n.text("也可在「系统设置 → 通用 → 语言与地区 → 翻译语言」下载。"))
                default:
                    Text(L10n.text("正在检查 \(pair.title)…"))
                }
                Button { refresh = UUID() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(L10n.text("刷新语言包状态"))
                .help(L10n.text("刷新语言包状态"))
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: refresh) {
            for attempt in 0...60 {
                let current = await pair.status()
                guard !Task.isCancelled else { return }
                status = current
                guard current == .supported, waiting, attempt < 60 else {
                    waiting = false
                    return
                }
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refresh = UUID()
        }
        .translationTask(configuration, action: prepare)
        .onDisappear { configuration = nil }
    }

    private nonisolated func prepare(_ session: TranslationSession) async {
        let succeeded: Bool
        do {
            try await session.prepareTranslation()
            succeeded = true
        } catch {
            succeeded = false
        }
        await MainActor.run {
            guard !Task.isCancelled else { return }
            waiting = succeeded
            failed = !succeeded
            refresh = UUID()
            configuration = nil
        }
    }

    private var detail: String {
        if configuration != nil { return L10n.text("正在准备…") }
        if failed { return L10n.text("未完成，可重试") }
        return waiting ? L10n.text("等待语言包就绪…") : L10n.text("需下载")
    }
}
