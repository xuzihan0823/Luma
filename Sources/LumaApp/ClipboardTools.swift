import AppKit
import SwiftUI
import LumaCore

@MainActor
final class ClipboardSettings: ObservableObject {
    private let defaults: UserDefaults
    var onChange: (() -> Void)?
    var onLimitsChanged: (() -> Void)?
    weak var historyController: ClipboardController?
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
    @Published var imageSearch: Bool {
        didSet {
            defaults.set(imageSearch, forKey: "Luma.search.imageText")
            onChange?()
        }
    }

    @Published var smartSearch: Bool {
        didSet {
            defaults.set(smartSearch, forKey: "Luma.search.smartImages")
            onChange?()
        }
    }

    var globalSearchEnabled: Bool { smartSearch || imageSearch }
    var searchAvailable: Bool { history || globalSearchEnabled }

    var availableFilters: [HistoryFilter] {
        guard history else { return [] }
        return HistoryFilter.allCases.filter { $0 != .images || smartSearch }
    }

    var searchTitle: String {
        globalSearchEnabled ? L10n.text("全局智能搜索") : L10n.text("剪贴板历史")
    }

    var searchMenuTitle: String? {
        guard searchAvailable else { return nil }
        return globalSearchEnabled ? L10n.text("全局智能搜索…") : L10n.text("剪贴板历史…")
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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        recovery = defaults.bool(forKey: "Luma.clipboard.recovery")
        history = defaults.bool(forKey: "Luma.clipboard.history")
        smartSearch = defaults.bool(forKey: "Luma.search.smartImages")
        imageSearch = defaults.bool(forKey: "Luma.search.imageText")
        let days = defaults.integer(forKey: "Luma.clipboard.days")
        self.days = Self.durations.contains(days) ? days : 7
        let count = defaults.integer(forKey: "Luma.clipboard.limit")
        limit = Self.counts.contains(count) ? count : 100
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
                if let model = settings.historyController {
                    ClearClipboardHistoryButton(model: model)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("开启后记录所有应用中新拷贝的内容，在本机加密存储。未标记为保密的密码等敏感内容也可能被记录。关闭后停止记录，保留已有历史。"))
                if settings.history {
                    Text(L10n.text("可在「快捷键」中更改组合键。上限 64 MB，单条 12 MB。超限或到期时自动清理，收藏除外。"))
                }
            }
        }
        Section {
            Toggle(isOn: $settings.smartSearch) {
                Text(L10n.text("智能识图"))
                Text(L10n.text("在本机为每张截图和剪贴板图片分类一次。关闭后，无法按场景或物体搜索图片。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $settings.imageSearch) {
                Text(L10n.text("图片文字搜索"))
                Text(L10n.text("在本机用文字识别（OCR）扫描图片。关闭后，无法在全局搜索中查找图中文字。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L10n.text("全局智能搜索"))
        } footer: {
            Text(L10n.text("两项可独立开关，关闭可降低内存占用。两项都关闭时，仍可查看截图历史。若已开启剪贴板历史，还可搜索复制的文本、链接和文件名。"))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ClearClipboardHistoryButton: View {
    @ObservedObject var model: ClipboardController
    @State private var clearing: Set<UUID> = []

    var body: some View {
        Button(L10n.text("清空历史…"), role: .destructive) {
            clearing = Set(model.entries.map(\.id))
        }
        .modifier(SettingsGlassButtonModifier(prominent: false))
        .disabled(model.entries.isEmpty)
        .alert(L10n.text("清空剪贴板历史和收藏？"),
               isPresented: Binding(get: { !clearing.isEmpty }, set: { if !$0 { clearing = [] } }),
               presenting: clearing) { ids in
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("清空历史"), role: .destructive) { Task { await model.apply(.delete(ids)) } }
        } message: { _ in
            Text(L10n.text("只删除 Luma 的记录，不影响系统剪贴板、原文件或截图历史。"))
        }
    }
}
