import ImageIO
import LumaCore
import SwiftUI

struct ClipboardPanel: View {
    @ObservedObject var model: ClipboardController
    @ObservedObject var settings: ClipboardSettings
    @FocusState private var searching: Bool
    @State private var clearing: Set<UUID> = []

    var body: some View {
        let items = model.items
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(settings.searchTitle).font(.headline).lineLimit(1).foregroundStyle(Color(nsColor: .labelColor))
                Spacer()
                if settings.recovery {
                    icon("arrow.triangle.2.circlepath", L10n.text("一键恢复剪贴板接力")) { model.onRecover?() }
                }
                if settings.history {
                    icon(model.paused ? "play.fill" : "pause.fill",
                         model.paused ? L10n.text("继续记录") : L10n.text("暂停记录")) { model.togglePause() }
                    icon("trash", L10n.text("清空剪贴板历史和收藏？")) { clearing = Set(model.entries.map(\.id)) }
                        .disabled(model.entries.isEmpty)
                }
            }
            .padding(.leading, 68)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(searchPrompt, text: $model.query)
                    .help(settings.imageSearch
                          ? L10n.text("图片文字在本机后台识别，索引加密保存。旧图在空闲时处理，已标记的打码前原图和旧版截图不参与搜索。")
                          : searchPrompt)
                    .focused($searching).textFieldStyle(.plain).foregroundStyle(Color(nsColor: .labelColor))
                if !model.query.isEmpty {
                    icon("xmark", L10n.text("清除搜索")) { model.query = "" }
                }
            }.padding(.horizontal, 8).frame(height: 32)
            Divider()
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
            if items.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: model.hasQuery ? "magnifyingglass" : "text.viewfinder")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(items) { item in
                                row(item, selected: item.id == (model.selected ?? items.first?.id))
                            }
                        }
                    }
                    .onChange(of: model.selected ?? items.first?.id) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            Divider()
            HStack {
                if model.importing { ProgressView().controlSize(.small) }
                if model.searching {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("正在搜索…"))
                } else if model.hasQuery && model.remaining > 0 {
                    Text(L10n.text("待识别 \(model.remaining) 张"))
                } else if model.incomplete {
                    Text(L10n.text("部分图片识别失败")).foregroundStyle(.orange)
                } else if model.hasQuery {
                    Text(L10n.text("\(items.count) 条结果"))
                } else if settings.history {
                    Text(model.paused ? L10n.text("已暂停记录") : "\(items.count) / \(settings.limit)")
                        .foregroundStyle(model.paused ? Color.orange : Color(nsColor: .secondaryLabelColor))
                }
                Spacer()
                Text(L10n.text("回车复制"))
                Text("⌘ 1–9").foregroundStyle(.secondary)
            }.font(.caption).monospacedDigit().foregroundStyle(Color(nsColor: .labelColor))
        }
        .padding(.horizontal, 16).padding(.top, 9).padding(.bottom, 14)
        .ignoresSafeArea(.container, edges: .top)
        .disabled(model.importing)
        .onAppear { searching = true }
        .alert(L10n.text("清空剪贴板历史和收藏？"),
               isPresented: Binding(get: { !clearing.isEmpty }, set: { if !$0 { clearing = [] } }),
               presenting: clearing) { ids in
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("清空历史"), role: .destructive) { Task { await model.apply(.delete(ids)) } }
        } message: { _ in
            Text(L10n.text("只删除 Luma 的记录，不影响系统剪贴板、原文件或截图历史。"))
        }
    }

    private func icon(_ symbol: String, _ label: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: symbol).frame(width: 17, height: 18) }
            .modifier(SettingsGlassButtonModifier(prominent: false)).controlSize(.small)
            .accessibilityLabel(label).help(label)
    }

    private var searchPrompt: String {
        if !settings.imageSearch { return L10n.text("搜索剪贴板历史") }
        return settings.history ? L10n.text("搜索剪贴板和截图中的文字") : L10n.text("搜索截图文字")
    }

    private var emptyTitle: String {
        if model.searching { return L10n.text("正在搜索…") }
        if model.hasQuery { return L10n.text("没有匹配的记录") }
        return settings.history ? L10n.text("暂无剪贴板历史") : L10n.text("搜索截图文字")
    }

    private func row(_ hit: HistoryHit, selected: Bool) -> some View {
        HStack(spacing: 7) {
            Button {
                model.choose(hit)
            } label: {
                HStack(spacing: 10) {
                    switch hit.source {
                    case .clipboard(let entry):
                        if case .png(let data) = entry.content {
                            ClipThumbnail(data: data).frame(width: 44, height: 40)
                        } else {
                            Image(systemName: entry.symbol).font(.title3).foregroundStyle(.secondary).frame(width: 32)
                        }
                    case .screenshot(let asset):
                        if let store = model.store {
                            HistoryImage(asset: asset, store: store, thumbnail: true)
                                .frame(width: 44, height: 40).clipped().id(asset.fileURL)
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(highlighted(hit.excerpt)).lineLimit(2).multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            if model.hasQuery {
                                switch hit.source {
                                case .clipboard: Text(L10n.text("剪贴板"))
                                case .screenshot(let asset): Text(asset.previewTitle)
                                }
                            }
                            Text(hit.source.date, format: .dateTime.month().day().hour().minute())
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 42).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Color(nsColor: .labelColor))
            switch hit.source {
            case .screenshot(let asset):
                actions(L10n.text("截图历史")) { model.performScreenshotAction(asset, action: $0) }
            case .clipboard(let entry):
                if case .png = entry.content {
                    actions(L10n.text("加入截图历史并…")) { model.reuse(entry, action: $0) }
                }
                icon(entry.favorite ? "star.fill" : "star", entry.favorite ? L10n.text("取消收藏") : L10n.text("收藏")) {
                    Task { await model.apply(.favorite(entry.id)) }
                }
                icon("xmark", L10n.text("删除")) { Task { await model.apply(.delete([entry.id])) } }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func highlighted(_ excerpt: String) -> AttributedString {
        var text = AttributedString(excerpt)
        let term = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty, let range = text.range(of: term, options: [.caseInsensitive, .widthInsensitive]) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
            text[range].backgroundColor = Color.yellow.opacity(0.3)
        }
        return text
    }

    private func actions(_ title: String, perform: @escaping (HistoryReuseAction) -> Void) -> some View {
        Menu {
            Section(title) {
                ForEach(HistoryReuseAction.allCases, id: \.self) { action in
                    Button(action.title, systemImage: action.symbol) { perform(action) }
                }
            }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.button).menuIndicator(.hidden)
        .modifier(SettingsGlassButtonModifier(prominent: false)).controlSize(.small)
        .accessibilityLabel(title)
    }
}

private struct ClipThumbnail: View {
    let data: Data
    @State private var preview: CGImage?
    var body: some View {
        Group {
            if let preview { Image(decorative: preview, scale: 2).resizable().scaledToFit() }
            else { Image(systemName: "photo") }
        }
        .task {
            let result = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 100
                ] as CFDictionary)
            }.value
            if !Task.isCancelled { preview = result }
        }
    }
}
