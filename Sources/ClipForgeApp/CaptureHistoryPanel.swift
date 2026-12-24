import AppKit
import ClipForgeCore
import ImageIO
import SwiftUI

typealias HistoryAction = @MainActor (CaptureAsset) -> Bool

@MainActor
final class CaptureHistoryPanelController: NSObject, NSWindowDelegate {
    private let store: AssetStore
    private let model: CaptureHistoryModel
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?

    var activeAssetID: UUID? { model.selectedAsset?.id }

    init(store: AssetStore, copy: @escaping HistoryAction, save: @escaping HistoryAction) {
        self.store = store
        self.model = CaptureHistoryModel(copy: copy, save: save)
    }

    func show() {
        if window == nil {
            let window = GlassPanelWindow(
                title: "截图历史", initialSize: CGSize(width: 860, height: 560), resizable: true,
                rootView: CaptureHistoryView(model: model)
            )
            window.delegate = self
            window.contentMinSize = NSSize(width: 680, height: 400)
            self.window = window
        }
        refreshIfOpen()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshIfOpen() {
        guard window != nil else { return }
        refreshTask?.cancel()
        refreshTask = Task { [store, model, weak window] in
            let opening = model.isLoading
            await model.reload(from: store)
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
    @Published private(set) var assets: [CaptureAsset] = []
    @Published private(set) var isLoading = true
    @Published var selectedID: UUID? {
        didSet { if oldValue != selectedID { feedback = nil } }
    }
    @Published private(set) var feedback: String?
    private var feedbackTask: Task<Void, Never>?
    private let copy: HistoryAction
    private let save: HistoryAction

    init(copy: @escaping HistoryAction, save: @escaping HistoryAction) {
        self.copy = copy
        self.save = save
    }

    var selectedAsset: CaptureAsset? { assets.first { $0.id == selectedID } }

    func reload(from store: AssetStore) async {
        let items = await store.recentAssets(limit: .max)
        guard !Task.isCancelled else { return }
        let initiallyEmpty = assets.isEmpty
        assets = items
        if initiallyEmpty {
            selectedID = items.first?.id
        } else if selectedAsset == nil {
            selectedID = nil
        }
        isLoading = false
    }

    func reset() {
        feedbackTask?.cancel()
        assets = []
        selectedID = nil
        isLoading = true
    }

    func copySelection() { perform(copy, success: "已复制") }
    func saveSelection() { perform(save, success: "已保存") }

    private func perform(_ action: HistoryAction, success: String) {
        feedbackTask?.cancel()
        feedback = nil
        guard let asset = selectedAsset, action(asset), selectedID == asset.id else { return }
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
    @FocusState private var listFocused: Bool

    var body: some View {
        Group {
            if model.isLoading {
                ProgressView("正在读取截图…")
            } else if model.assets.isEmpty {
                ContentUnavailableView("暂无截图", systemImage: "photo.on.rectangle.angled",
                                       description: Text("新截图会显示在这里。"))
                    .guideTarget(.empty, in: model.guide)
                    .overlay(alignment: .topTrailing) { FeatureGuideButton(guide: model.guide).padding() }
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    if let asset = model.selectedAsset {
                        detail(asset)
                    } else {
                        ContentUnavailableView("选择一张截图", systemImage: "photo")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("截图历史").font(.headline)
                FeatureGuideButton(guide: model.guide)
                Spacer()
                Text("\(model.assets.count) 张").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.leading, 86)
            .padding(.trailing, 16)
            .frame(height: 54)
            List(selection: $model.selectedID) {
                ForEach(model.assets, id: \.id) { asset in
                    HStack(spacing: 10) {
                        HistoryImage(asset: asset, thumbnail: true)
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
                }
            }
            .listStyle(.sidebar)
            .guideTarget(.list, in: model.guide)
            .scrollContentBackground(.hidden)
            .focused($listFocused)
            .onAppear { listFocused = true }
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
            HistoryImage(asset: asset, thumbnail: false)
                .id(asset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(12)
                .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal)
            HStack(spacing: 12) {
                if let feedback = model.feedback {
                    Label(feedback, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("另存为…", systemImage: "square.and.arrow.down", action: model.saveSelection)
                    .keyboardShortcut("s")
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                Button("复制图片", systemImage: "doc.on.doc", action: model.copySelection)
                    .keyboardShortcut("c")
                    .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .controlSize(.large)
            .guideTarget(.actions, in: model.guide)
            .padding()
        }
    }
}

// Decode one image at a time so scrolling past large captures cannot fan out full PNG decodes.
actor HistoryImageLoader {
    static let shared = HistoryImageLoader()

    func image(for asset: CaptureAsset, thumbnail: Bool) -> CGImage? {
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
                    ContentUnavailableView("无法预览截图", systemImage: "photo.badge.exclamationmark")
                }
            } else if !thumbnail {
                ProgressView()
            }
        }
        .task {
            let preview = await HistoryImageLoader.shared.image(for: asset, thumbnail: thumbnail)
            guard !Task.isCancelled else { return }
            image = preview
            failed = preview == nil
        }
    }
}
