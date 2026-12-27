import LumaCore
import AppKit
import SwiftUI

/// Zero is the existing on-disk value for keeping captures indefinitely.
@MainActor
final class HistoryRetention: ObservableObject {
    static let options = [1, 7, 30, 0]
    private static let key = "ClipForge.historyRetentionDays"
    private let defaults: UserDefaults
    private let confirm: @MainActor (Int) -> Bool
    private let onChange: () -> Void
    @Published private(set) var days: Int

    init(defaults: UserDefaults = .standard,
         confirm: @escaping @MainActor (Int) -> Bool = HistoryRetention.confirmShortening,
         onChange: @escaping () -> Void = {}) {
        self.defaults = defaults
        self.confirm = confirm
        self.onChange = onChange
        days = defaults.object(forKey: Self.key) as? Int ?? 7
    }

    static func label(_ days: Int) -> String {
        switch days {
        case 0: L10n.text("永久保留")
        case 1: L10n.text("1 天")
        default: L10n.text("\(days) 天")
        }
    }

    func select(_ newDays: Int) {
        guard Self.options.contains(newDays), newDays != days else { return }
        if newDays > 0 && (days == 0 || newDays < days) {
            guard confirm(newDays) else { return }
        }
        defaults.set(newDays, forKey: Self.key)
        days = newDays
        onChange()
    }

    private static func confirmShortening(_ days: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = L10n.text("将新截图保留时间缩短到 \(label(days))？")
        alert.informativeText = L10n.text("启用历史管理后创建、已超过期限的截图将被永久清理。正在预览、编辑或贴图的截图会等到关闭后再清理。旧版截图和另存的文件不受影响。")
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: L10n.text("缩短并清理")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct HistoryRetentionSection: View {
    @ObservedObject var retention: HistoryRetention

    var body: some View {
        Section {
            HStack {
                Text(L10n.text("新截图保留时间"))
                Spacer()
                if #available(macOS 26.0, *) {
                    durationMenu
                        .buttonStyle(.plain)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    durationMenu.buttonStyle(.bordered)
                }
            }
        } header: {
            Text(L10n.text("截图历史"))
        } footer: {
            Text(retention.days == 0
                 ? L10n.text("不自动清理截图历史。另存的文件不受影响。")
                 : L10n.text("到期后自动清理历史中的截图，包括打码前的原图。正在使用的截图和另存的文件会保留。"))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var durationMenu: some View {
        Menu {
            Picker(L10n.text("新截图保留时间"), selection: Binding(get: { retention.days }, set: retention.select)) {
                ForEach(HistoryRetention.options, id: \.self) { days in
                    Text(HistoryRetention.label(days)).tag(days)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack {
                Text(HistoryRetention.label(retention.days))
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .accessibilityLabel(L10n.text("新截图保留时间"))
        .accessibilityValue(HistoryRetention.label(retention.days))
    }
}
