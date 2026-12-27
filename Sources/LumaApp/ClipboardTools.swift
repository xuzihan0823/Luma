import AppKit
import SwiftUI
import LumaCore
import UniformTypeIdentifiers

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

    var searchTitle: String {
        if smartSearch { return history ? L10n.text("全局历史搜索") : L10n.text("搜索图片") }
        if !imageSearch { return L10n.text("剪贴板历史") }
        return history ? L10n.text("全局历史搜索") : L10n.text("搜索截图文字")
    }

    var searchMenuTitle: String? {
        if smartSearch { return history ? L10n.text("全局历史搜索…") : L10n.text("搜索图片…") }
        if !imageSearch { return history ? L10n.text("剪贴板历史…") : nil }
        return history ? L10n.text("全局历史搜索…") : L10n.text("搜索截图文字…")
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
        smartSearch = defaults.bool(forKey: "Luma.search.smartImages")
        imageSearch = defaults.bool(forKey: "Luma.search.imageText")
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
                ForEach(settings.excluded, id: \.self) { id in
                    HStack {
                        Text(id).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(L10n.text("移除")) { settings.excluded.removeAll { $0 == id } }
                            .modifier(SettingsGlassButtonModifier(prominent: false))
                    }
                }
                HStack {
                    Button(L10n.text("排除应用…")) { settings.excludeApp() }
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                    Spacer()
                    if let model = settings.historyController {
                        ClearClipboardHistoryButton(model: model)
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("开启后记录新拷贝的内容，在本机加密存储。未标记的敏感内容也可能被记录。关闭后停止记录，保留已有历史。"))
                if settings.history {
                    Text(L10n.text("可在「快捷键」中更改组合键。上限 64 MB，单条 12 MB。超限或到期时自动清理，收藏除外。"))
                }
            }
        }
        Section {
            Toggle(L10n.text("智能识图"), isOn: $settings.smartSearch)
        } footer: {
            Text(L10n.text("在本机空闲时为截图和剪贴板图片分类，可搜索“海边”“猫咪”等关键词。标签加密保存，关闭后停止分类并释放内存索引。"))
        }
        Section {
            Toggle(L10n.text("图片文字搜索"), isOn: $settings.imageSearch)
        } footer: {
            Text(L10n.text("在本机后台识别截图和剪贴板历史中的图片文字。关闭后停止识别并释放内存索引，保留加密缓存和手动提取文字功能。"))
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
