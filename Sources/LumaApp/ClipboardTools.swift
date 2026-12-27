import AppKit
import SwiftUI
import LumaCore
import UniformTypeIdentifiers

@MainActor
final class ClipboardSettings: ObservableObject {
    private let defaults: UserDefaults
    var onChange: (() -> Void)?
    var onLimitsChanged: (() -> Void)?
    static let durations = [1, 7, 30]
    static let counts = [50, 100, 200, 500]

    @Published var recovery: Bool {
        didSet {
            defaults.set(recovery, forKey: "Luma.clipboard.recovery")
            onChange?()
        }
    }
    @Published var history: Bool {
        didSet {
            defaults.set(history, forKey: "Luma.clipboard.history")
            onChange?()
        }
    }
    @Published var autoPaste: Bool {
        didSet { defaults.set(autoPaste, forKey: "Luma.clipboard.paste") }
    }
    @Published var days: Int {
        didSet {
            defaults.set(days, forKey: "Luma.clipboard.days")
            onLimitsChanged?()
        }
    }
    @Published var limit: Int {
        didSet {
            defaults.set(limit, forKey: "Luma.clipboard.limit")
            onLimitsChanged?()
        }
    }
    @Published var excluded: [String] {
        didSet { defaults.set(excluded, forKey: "Luma.clipboard.excluded") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        recovery = defaults.bool(forKey: "Luma.clipboard.recovery")
        history = defaults.bool(forKey: "Luma.clipboard.history")
        autoPaste = defaults.bool(forKey: "Luma.clipboard.paste")
        let days = defaults.integer(forKey: "Luma.clipboard.days")
        self.days = Self.durations.contains(days) ? days : 7
        let count = defaults.integer(forKey: "Luma.clipboard.limit")
        limit = Self.counts.contains(count) ? count : 100
        excluded = defaults.stringArray(forKey: "Luma.clipboard.excluded") ?? []
    }

    func excludeApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let ids = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        excluded = Set(excluded + ids).sorted()
    }
}

struct ClipboardSettingsSection: View {
    @ObservedObject var settings: ClipboardSettings

    var body: some View {
        Section {
            Toggle(L10n.text("一键恢复剪贴板接力"), isOn: $settings.recovery)
        } header: {
            Text(L10n.text("剪贴板"))
        } footer: {
            Text(L10n.text("仅在点击菜单栏中的恢复命令时重启本机接力服务，可能短暂中断其他接力任务。"))
        }
        Section {
            Toggle(L10n.text("剪贴板历史"), isOn: $settings.history)
            if settings.history {
                Picker(L10n.text("保留时间"), selection: $settings.days) {
                    ForEach(ClipboardSettings.durations, id: \.self) { Text(HistoryRetention.label($0)).tag($0) }
                }
                .pickerStyle(.menu).menuStyle(.button).modifier(SettingsGlassButtonModifier(prominent: false))
                Picker(L10n.text("记录上限"), selection: $settings.limit) {
                    ForEach(ClipboardSettings.counts, id: \.self) { Text(String($0)).tag($0) }
                }
                .pickerStyle(.menu).menuStyle(.button).modifier(SettingsGlassButtonModifier(prominent: false))
                Toggle(L10n.text("自动粘贴到原应用（需辅助功能权限）"), isOn: $settings.autoPaste)
                    .onChange(of: settings.autoPaste) { _, enabled in
                        if enabled {
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        }
                    }
                ForEach(settings.excluded, id: \.self) { id in
                    HStack {
                        Text(id).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(L10n.text("移除")) { settings.excluded.removeAll { $0 == id } }
                            .modifier(SettingsGlassButtonModifier(prominent: false))
                    }
                }
                Button(L10n.text("排除应用…")) { settings.excludeApp() }
                    .modifier(SettingsGlassButtonModifier(prominent: false))
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("开启后记录新拷贝的内容，在本机加密存储。未标记的敏感内容也可能被记录。关闭后停止记录，保留已有历史。"))
                if settings.history {
                    Text(L10n.text("可在「快捷键」中更改组合键。上限 64 MB，单条 12 MB。超限或到期时自动清理，收藏除外。"))
                }
            }
        }
    }
}
