import ImageIO
import LumaCore
import SwiftUI

enum SearchPaletteLayout {
    static let width: CGFloat = 640
    static let barHeight: CGFloat = 54
    static let gap: CGFloat = 10
    static let actionSize: CGFloat = 54
    static let actionSpacing: CGFloat = 10
    static let cardRadius: CGFloat = 22
    static let cardTopPadding: CGFloat = 8
    static let cardBottomPadding: CGFloat = 8
    static let cardGap: CGFloat = 8
    static let footerHeight: CGFloat = 28
    static let emptyHeight: CGFloat = 104
    static let messageHeight: CGFloat = 28
    static let rowHeight: CGFloat = 52
    static let rowSpacing: CGFloat = 2
    static let maxVisibleRows = 6
    static let dividerHeight: CGFloat = 1

    static func listHeight(rows: Int) -> CGFloat {
        let shown = min(rows, maxVisibleRows)
        guard shown > 0 else { return 0 }
        return CGFloat(shown) * rowHeight + CGFloat(shown - 1) * rowSpacing
    }

    static func cardHeight(itemCount: Int, hasMessage: Bool) -> CGFloat {
        let body = itemCount == 0 ? emptyHeight : listHeight(rows: itemCount)
        return cardTopPadding + (hasMessage ? messageHeight : 0) + body + cardGap + dividerHeight + footerHeight + cardBottomPadding
    }

    static func windowHeight(itemCount: Int, hasMessage: Bool) -> CGFloat {
        barHeight + gap + cardHeight(itemCount: itemCount, hasMessage: hasMessage)
    }
}

private extension HistoryFilter {
    var symbol: String {
        switch self {
        case .favorites: "star"
        case .images: "photo"
        case .links: "link"
        case .files: "folder"
        }
    }

    var title: String {
        switch self {
        case .favorites: L10n.text("搜索收藏")
        case .images: L10n.text("搜索图片")
        case .links: L10n.text("搜索链接")
        case .files: L10n.text("搜索文件")
        }
    }
}

struct ClipboardPanel: View {
    @ObservedObject var model: ClipboardController
    @ObservedObject var settings: ClipboardSettings
    @FocusState private var searching: Bool
    @State private var clearing: Set<UUID> = []
    @State private var appeared = false
    @State private var revealedActions = 0
    @Namespace private var barGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [HistoryHit] { model.items }

    var body: some View {
        VStack(spacing: SearchPaletteLayout.gap) {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 8) { searchBar }
            } else {
                searchBar
            }
            if model.hasQuery {
                resultsCard
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: model.hasQuery)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .scaleEffect(reduceMotion || appeared ? 1 : 0.88)
        .opacity(appeared ? 1 : 0)
        .disabled(model.importing)
        .onAppear {
            searching = true
            DispatchQueue.main.async { searching = true }
            guard !reduceMotion else {
                appeared = true
                return
            }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86, blendDuration: 0)) { appeared = true }
        }
        .task {
            let count = HistoryFilter.allCases.count
            guard !reduceMotion, settings.history else {
                revealedActions = count
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(260))
                for step in 1...count {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { revealedActions = step }
                    if step < count { try await Task.sleep(for: .milliseconds(55)) }
                }
            } catch { return }
        }
        .alert(L10n.text("清空剪贴板历史和收藏？"),
               isPresented: Binding(get: { !clearing.isEmpty }, set: { if !$0 { clearing = [] } }),
               presenting: clearing) { ids in
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("清空历史"), role: .destructive) { Task { await model.apply(.delete(ids)) } }
        } message: { _ in
            Text(L10n.text("只删除 Luma 的记录，不影响系统剪贴板、原文件或截图历史。"))
        }
    }

    private var searchBar: some View {
        HStack(spacing: SearchPaletteLayout.actionSpacing) {
            searchField
            if settings.history {
                ForEach(HistoryFilter.allCases.prefix(revealedActions), id: \.self) { filter in
                    filterButton(filter)
                }
            }
        }
        .frame(height: SearchPaletteLayout.barHeight)
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(.secondary)
            TextField(searchPrompt, text: $model.query)
                .help(settings.imageSearch
                      ? L10n.text("图片文字在本机后台识别，索引加密保存。旧图在空闲时处理，已标记的打码前原图和旧版截图不参与搜索。")
                      : searchPrompt)
                .focused($searching).textFieldStyle(.plain)
                .font(.system(size: 19))
                .foregroundStyle(Color(nsColor: .labelColor))
            if !model.hasQuery, let message = model.message {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(message).accessibilityLabel(message)
            }
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                    searching = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.text("清除搜索"))
                .accessibilityLabel(L10n.text("清除搜索"))
            }
            if settings.history || settings.recovery { moreMenu }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .frame(height: SearchPaletteLayout.barHeight)
        .modifier(SpotlightGlassSurface(shape: Capsule(), id: "search", namespace: barGlass))
    }

    private var resultsCard: some View {
        VStack(spacing: 0) {
            if let message = model.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: SearchPaletteLayout.messageHeight)
            }
            if items.isEmpty {
                emptyState
                    .frame(height: SearchPaletteLayout.emptyHeight)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: SearchPaletteLayout.rowSpacing) {
                            ForEach(items) { item in
                                row(item, selected: item.id == (model.selected ?? items.first?.id))
                            }
                        }
                    }
                    .onChange(of: model.selected ?? items.first?.id) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .frame(height: SearchPaletteLayout.listHeight(rows: items.count))
            }
            Divider().opacity(0.5).padding(.horizontal, 14)
                .frame(height: SearchPaletteLayout.dividerHeight)
                .padding(.top, SearchPaletteLayout.cardGap)
            footer
        }
        .padding(.top, SearchPaletteLayout.cardTopPadding)
        .padding(.bottom, SearchPaletteLayout.cardBottomPadding)
        .frame(height: SearchPaletteLayout.cardHeight(itemCount: items.count, hasMessage: model.message != nil))
        .modifier(SpotlightGlassSurface(shape: RoundedRectangle(cornerRadius: SearchPaletteLayout.cardRadius,
                                                                style: .continuous)))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if model.searching {
                ProgressView().controlSize(.small)
                Text(L10n.text("正在搜索…"))
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                Text(L10n.text("没有匹配的记录")).font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if model.importing { ProgressView().controlSize(.small) }
            if model.searching {
                ProgressView().controlSize(.small)
                Text(L10n.text("正在搜索…"))
            } else if model.remaining > 0 {
                Text(L10n.text("待识别 \(model.remaining) 张"))
            } else if model.incomplete {
                Text(L10n.text("部分图片识别失败")).foregroundStyle(.orange)
            } else {
                Text(L10n.text("\(items.count) 条结果"))
            }
            Spacer(minLength: 8)
            Text(L10n.text("回车复制"))
            Text("⌘ 1–9").foregroundStyle(.secondary)
        }
        .font(.caption).monospacedDigit()
        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        .padding(.horizontal, 18)
        .frame(height: SearchPaletteLayout.footerHeight)
    }

    private func filterButton(_ filter: HistoryFilter) -> some View {
        let active = model.filter == filter
        return Button {
            model.toggleFilter(filter)
            searching = true
        } label: {
            Image(systemName: filter.symbol)
                .symbolVariant(active ? .fill : .none)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color(nsColor: .labelColor))
                .frame(width: SearchPaletteLayout.actionSize, height: SearchPaletteLayout.actionSize)
                .contentShape(Circle())
                .modifier(SpotlightGlassSurface(shape: Circle(), interactive: true,
                                                id: filter.symbol, namespace: barGlass))
        }
        .buttonStyle(.plain)
        .transition(.scale(scale: 0.2, anchor: .leading).combined(with: .opacity))
        .help(filter.title)
        .accessibilityLabel(filter.title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var moreMenu: some View {
        Menu {
            if settings.history {
                Button(model.paused ? L10n.text("继续记录") : L10n.text("暂停记录"),
                       systemImage: model.paused ? "play.fill" : "pause.fill") { model.togglePause() }
            }
            if settings.recovery {
                Button(L10n.text("一键恢复剪贴板接力"), systemImage: "arrow.triangle.2.circlepath") { model.onRecover?() }
            }
            if settings.history {
                Divider()
                Button(L10n.text("清空历史"), systemImage: "trash", role: .destructive) {
                    clearing = Set(model.entries.map(\.id))
                }
                .disabled(model.entries.isEmpty)
            }
        } label: {
            Image(systemName: model.paused ? "pause.fill" : "ellipsis")
                .frame(width: 18, height: 18)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .modifier(SettingsGlassButtonModifier(prominent: false))
        .buttonBorderShape(.circle)
        .fixedSize()
        .help(L10n.text("更多操作"))
        .accessibilityLabel(L10n.text("更多操作"))
    }

    private func icon(_ symbol: String, _ label: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: symbol).frame(width: 17, height: 18) }
            .modifier(SettingsGlassButtonModifier(prominent: false)).controlSize(.small)
            .accessibilityLabel(label).help(label)
    }

    private var searchPrompt: String {
        if model.filter == .images && !settings.imageSearch { return L10n.text("按日期或截图类型搜索") }
        if let filter = model.filter { return filter.title }
        if !settings.imageSearch { return L10n.text("搜索剪贴板历史") }
        return settings.history ? L10n.text("搜索剪贴板和截图中的文字") : L10n.text("搜索截图文字")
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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(highlighted(hit.excerpt)).lineLimit(2).multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            switch hit.source {
                            case .clipboard: Text(L10n.text("剪贴板"))
                            case .screenshot(let asset): Text(asset.previewTitle)
                            }
                            Text(hit.source.date, format: .dateTime.month().day().hour().minute())
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: SearchPaletteLayout.rowHeight)
                .contentShape(Rectangle())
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
        .padding(.horizontal, 8)
        .frame(height: SearchPaletteLayout.rowHeight)
        .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6)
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

private struct SpotlightGlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var interactive = false
    var id: String?
    var namespace: Namespace.ID?
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let glass = content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            if let id, let namespace {
                glass.glassEffectID(id, in: namespace)
            } else {
                glass
            }
        } else {
            content
                .background(shape.fill(.ultraThinMaterial))
                .overlay(
                    shape.strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08),
                        lineWidth: 0.6
                    )
                )
        }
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
