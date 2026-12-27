import AppKit
import LumaCore
import ImageIO
import SwiftUI

typealias HistoryAction = @MainActor (CaptureAsset) async -> Bool
typealias HistoryReuseHandler = @MainActor (CaptureAsset, HistoryReuseAction) -> Void
typealias HistoryDeleteHandler = @MainActor (Set<UUID>) async throws -> Set<UUID>

enum HistoryReuseAction: CaseIterable {
    case ocr, translate, pin, blur

    var title: String {
        switch self {
        case .ocr: L10n.text("提取文字")
        case .translate: L10n.text("翻译")
        case .pin: L10n.text("贴图")
        case .blur: L10n.text("打码")
        }
    }

    var symbol: String {
        switch self {
        case .ocr: "text.viewfinder"
        case .translate: "globe"
        case .pin: "pin"
        case .blur: "eraser"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .ocr: "o"
        case .translate: "t"
        case .pin: "p"
        case .blur: "b"
        }
    }
}

@MainActor
final class CaptureHistoryPanelController: NSObject, NSWindowDelegate {
    private let store: AssetStore
    private let model: CaptureHistoryModel
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?

    var activeAssetID: UUID? { model.selectedAsset?.id }
    var activeAssetIDs: Set<UUID> { model.selectedIDs }

    init(
        store: AssetStore, copy: @escaping HistoryAction, save: @escaping HistoryAction,
        onAction: @escaping HistoryReuseHandler = { _, _ in },
        onDelete: @escaping HistoryDeleteHandler = { _ in [] }
    ) {
        self.store = store
        self.model = CaptureHistoryModel(copy: copy, save: save, onAction: onAction, onDelete: onDelete)
    }

    func show() {
        if window == nil {
            let window = GlassPanelWindow(
                title: L10n.text("截图历史"), initialSize: CGSize(width: 860, height: 560), resizable: true,
                rootView: CaptureHistoryView(model: model, store: store)
            )
            window.delegate = self
            window.contentMinSize = NSSize(width: 680, height: 400)
            self.window = window
        }
        refreshIfOpen(recheckFiles: true)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshIfOpen(recheckFiles: Bool = false) {
        guard window != nil else { return }
        refreshTask?.cancel()
        refreshTask = Task { [store, model, weak window] in
            let opening = model.isLoading
            await model.reload(from: store, recheckFiles: recheckFiles)
            guard opening, !Task.isCancelled, let window, window.isVisible else { return }
            window.layoutIfNeeded()
            model.guide.showOnce()
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        model.guide.dismiss()
        window = nil
        model.reset()
    }
}

@MainActor
final class CaptureHistoryModel: ObservableObject {
    let guide = FeatureGuide(.history)
    @Published private var history = AssetHistory()
    @Published private(set) var nextPageID = UUID()
    private var requestID: UUID?
    @Published private var exportTask: Task<Bool, Never>?
    var assets: [CaptureAsset] { history.items }
    var hasMore: Bool { history.hasMore }
    var hasOnlyMissingAssets: Bool { assets.isEmpty && history.hasRecords }
    var isExporting: Bool { exportTask != nil }
    @Published private(set) var isLoading = true
    @Published var selectedIDs: Set<UUID> = [] {
        didSet { if oldValue != selectedIDs { feedback = nil } }
    }
    @Published private(set) var isDeleting = false
    @Published var notice: String?
    @Published private(set) var feedback: String?
    private var feedbackTask: Task<Void, Never>?
    private var session = UUID()
    private let copy: HistoryAction
    private let save: HistoryAction
    private let onAction: HistoryReuseHandler
    private let onDelete: HistoryDeleteHandler

    init(
        copy: @escaping HistoryAction, save: @escaping HistoryAction,
        onAction: @escaping HistoryReuseHandler = { _, _ in },
        onDelete: @escaping HistoryDeleteHandler = { _ in [] }
    ) {
        self.copy = copy
        self.save = save
        self.onAction = onAction
        self.onDelete = onDelete
    }

    var selectedID: UUID? {
        get { selectedIDs.count == 1 ? selectedIDs.first : nil }
        set { selectedIDs = newValue.map { [$0] } ?? [] }
    }

    var selectedAsset: CaptureAsset? {
        guard let selectedID else { return nil }
        return assets.first { $0.id == selectedID }
    }

    func reload(from store: AssetStore, recheckFiles: Bool = true) async {
        await update(from: store, loadMore: false, recheckFiles: recheckFiles)
    }

    func loadNextPage(from store: AssetStore) async {
        guard !isLoading, hasMore, requestID == nil else { return }
        await update(from: store, loadMore: true, recheckFiles: false)
    }

    private func update(from store: AssetStore, loadMore: Bool, recheckFiles: Bool) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        requestID = request
        defer { if requestID == request { requestID = nil } }
        let result = await store.history(updating: history, loadMore: loadMore, recheckFiles: recheckFiles)
        guard requestID == request, !Task.isCancelled else { return }
        let initiallyEmpty = assets.isEmpty
        history = result
        if initiallyEmpty {
            selectedID = assets.first?.id
        } else {
            selectedIDs.formIntersection(assets.map(\.id))
        }
        isLoading = false
        nextPageID = request
    }

    func reset() {
        session = UUID()
        requestID = nil
        feedbackTask?.cancel()
        exportTask?.cancel()
        exportTask = nil
        history = AssetHistory()
        selectedIDs = []
        isLoading = true
        isDeleting = false
        notice = nil
    }

    func reuseSelection(_ action: HistoryReuseAction) {
        guard !isDeleting, let asset = selectedAsset else { return }
        onAction(asset, action)
    }

    func delete(
        all: Bool, from store: AssetStore,
        confirm: @MainActor (Int, Bool) -> Bool = CaptureHistoryModel.confirmDeletion
    ) async {
        guard !isLoading, !isDeleting else { return }
        let current = session
        isDeleting = true
        defer { if current == session { isDeleting = false } }

        // Freeze the exact scope before asking. A later capture must survive even a "clear all".
        let ids = all ? await store.allAssetIDs() : selectedIDs.intersection(assets.map(\.id))
        guard current == session, !Task.isCancelled, !ids.isEmpty else { return }
        guard confirm(ids.count, all), current == session, !Task.isCancelled else { return }
        do {
            let removed = try await onDelete(ids)
            guard current == session, !Task.isCancelled else { return }
            await reload(from: store, recheckFiles: false)
            guard current == session, !Task.isCancelled else { return }
            let skipped = ids.subtracting(removed).count
            if skipped > 0 {
                notice = L10n.text("已跳过 \(skipped) 条正在使用或已失效的记录。请先关闭相关窗口，再重试。")
            }
        } catch {
            guard current == session, !Task.isCancelled else { return }
            notice = L10n.text("删除失败。\(error.localizedDescription)")
        }
    }

    private static func confirmDeletion(count: Int, all: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = all ? L10n.text("清空全部 \(count) 条截图历史？") : L10n.text("删除所选的 \(count) 条截图历史？")
        alert.informativeText = L10n.text("将永久删除这些记录及其历史图片，可能包括打码前原图和旧版截图。此操作无法撤销。\n正在其他窗口使用的截图会跳过。另存的副本不受影响。")
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: all ? L10n.text("清空历史") : L10n.text("删除")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func copySelection() async { await perform(copy, success: L10n.text("已复制")) }
    func saveSelection() async { await perform(save, success: L10n.text("已保存")) }

    private func perform(_ action: @escaping HistoryAction, success: String) async {
        guard !isDeleting, !isExporting, !Task.isCancelled, let asset = selectedAsset else { return }
        feedbackTask?.cancel()
        feedback = nil
        let current = session
        let task = Task { !Task.isCancelled ? await action(asset) : false }
        exportTask = task
        let succeeded = await task.value
        guard session == current else { return }
        exportTask = nil
        guard succeeded, !Task.isCancelled, selectedID == asset.id else { return }
        feedback = success
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.feedback = nil
        }
    }
}

private struct CaptureHistoryView: View {
    @ObservedObject var model: CaptureHistoryModel
    let store: AssetStore
    @FocusState private var listFocused: Bool

    var body: some View {
        Group {
            if model.isLoading {
                ProgressView(L10n.text("正在读取截图…"))
            } else if model.assets.isEmpty {
                ContentUnavailableView {
                    Label(L10n.text("暂无截图"), systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(model.hasOnlyMissingAssets ? L10n.text("历史图片已丢失或无法读取。") : L10n.text("新截图会显示在这里。"))
                } actions: {
                    if model.hasOnlyMissingAssets { clearButton }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .guideTarget(.empty, in: model.guide)
                .overlay(alignment: .topTrailing) { FeatureGuideButton(guide: model.guide).padding() }
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    if let asset = model.selectedAsset {
                        detail(asset)
                    } else {
                        let count = model.selectedIDs.count
                        ContentUnavailableView {
                            if count > 1 {
                                Label(L10n.text("已选择 \(count) 张截图"), systemImage: "photo.stack")
                            } else {
                                Label(L10n.text("选择一张截图"), systemImage: "photo")
                            }
                        } description: {
                            Text(L10n.text("按住 ⌘ 点按可增减选择，按住 ⇧ 点按可连续选择。"))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .disabled(model.isDeleting)
        .alert(L10n.text("截图历史"), isPresented: Binding(
            get: { model.notice != nil }, set: { if !$0 { model.notice = nil } }
        )) {
            Button(L10n.text("好"), role: .cancel) {}
        } message: {
            Text(model.notice ?? "")
        }
    }

    private var clearButton: some View {
        Button(L10n.text("清空历史…")) { Task { await model.delete(all: true, from: store) } }
            .modifier(SettingsGlassButtonModifier(prominent: false))
    }

    private func deleteSelection() {
        Task { await model.delete(all: false, from: store) }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L10n.text("截图历史")).font(.headline)
                FeatureGuideButton(guide: model.guide)
                Spacer()
                Text(model.hasMore ? L10n.text("\(model.assets.count)+ 张") : L10n.text("\(model.assets.count) 张"))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.leading, 86)
            .padding(.trailing, 16)
            .frame(height: 54)
            List(selection: $model.selectedIDs) {
                ForEach(model.assets, id: \.id) { asset in
                    HStack(spacing: 10) {
                        HistoryImage(asset: asset, store: store, thumbnail: true)
                            .id(asset)
                            .frame(width: 64, height: 46)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(asset.redactionLabel ?? asset.mode.displayName).fontWeight(.medium)
                            Text(asset.createdAt.formatted(date: .numeric, time: .standard))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(asset.id)
                    // The last row moves as pages arrive. A persistent footer can retrigger while
                    // still visible and inadvertently load the entire history at once.
                    .task(id: asset.id == model.assets.last?.id ? model.nextPageID : nil) {
                        guard asset.id == model.assets.last?.id else { return }
                        await model.loadNextPage(from: store)
                    }
                }
            }
            .listStyle(.sidebar)
            .guideTarget(.list, in: model.guide)
            .scrollContentBackground(.hidden)
            .focused($listFocused)
            .onAppear { listFocused = true }
            .onDeleteCommand(perform: deleteSelection)
            HStack {
                Button(L10n.text("删除所选…"), systemImage: "trash", action: deleteSelection)
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selectedIDs.isEmpty)
                Spacer()
                clearButton
            }
            .padding(.horizontal, 14)
            .frame(height: 64)
        }
        .frame(width: 248)
    }

    private func detail(_ asset: CaptureAsset) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(asset.previewTitle).font(.headline)
                Spacer()
                Text("\(asset.pixelWidth, format: .number.grouping(.never)) × \(asset.pixelHeight, format: .number.grouping(.never)) px")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .frame(height: 54)
            HistoryImage(asset: asset, store: store, thumbnail: false)
                .id(asset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(12)
                .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .bottom) {
                    if let feedback = model.feedback {
                        Label(feedback, systemImage: "checkmark.circle.fill")
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.bottom, 12)
                    }
                }
                .padding(.horizontal)
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    reuseButtons.labelStyle(.titleAndIcon)
                    reuseButtons.labelStyle(.iconOnly)
                }
                Spacer(minLength: 0)
                Button(L10n.text("另存为…"), systemImage: "square.and.arrow.down") { Task { await model.saveSelection() } }
                    .disabled(model.isExporting)
                    .keyboardShortcut("s")
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                Button(L10n.text("复制图片"), systemImage: "doc.on.doc") { Task { await model.copySelection() } }
                    .disabled(model.isExporting)
                    .keyboardShortcut("c")
                    .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .guideTarget(.actions, in: model.guide)
            .padding(.horizontal, 14)
            .frame(height: 64)
        }
    }

    private var reuseButtons: some View {
        HStack(spacing: 6) {
            ForEach(HistoryReuseAction.allCases, id: \.self) { action in
                Button(action.title, systemImage: action.symbol) { model.reuseSelection(action) }
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                    .keyboardShortcut(action.shortcut)
                    .help(action.title)
                    .accessibilityLabel(action.title)
            }
        }
    }
}

// Decode one image at a time so scrolling past large captures cannot fan out full PNG decodes.
actor HistoryImageLoader {
    static let shared = HistoryImageLoader()

    func image(for asset: CaptureAsset, thumbnail: Bool, store: AssetStore? = nil) async -> CGImage? {
        if thumbnail, let store {
            return await HistoryThumbnailCache.shared.image(for: asset, store: store)
        }
        let file = thumbnail ? (asset.thumbnailURL ?? asset.fileURL) : asset.fileURL
        guard !Task.isCancelled, let url = file,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { return nil }
        // Bound the decoded area while preserving more detail along the scrolling axis.
        let ratio = Double(max(width, height)) / Double(min(width, height))
        let maxPixelSize = thumbnail ? min(1024, Int(160 * sqrt(ratio))) : min(16384, Int(2560 * sqrt(ratio)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct HistoryImage: View {
    let asset: CaptureAsset
    let store: AssetStore
    let thumbnail: Bool
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                let picture = Image(decorative: image, scale: 1).resizable()
                if thumbnail {
                    picture.scaledToFill()
                } else if image.height > 2 * image.width {
                    ScrollView(.vertical) { picture.scaledToFit() }
                } else if image.width > 3 * image.height {
                    ScrollView(.horizontal) { picture.scaledToFit() }
                } else {
                    picture.scaledToFit()
                }
            } else if failed {
                if thumbnail {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                } else {
                    ContentUnavailableView(L10n.text("无法预览截图"), systemImage: "photo.badge.exclamationmark")
                }
            } else if !thumbnail {
                ProgressView()
            }
        }
        .task {
            let preview = await HistoryImageLoader.shared.image(for: asset, thumbnail: thumbnail, store: store)
            guard !Task.isCancelled else { return }
            image = preview
            failed = preview == nil
        }
    }
}
