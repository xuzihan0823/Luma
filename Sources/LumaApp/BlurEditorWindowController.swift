import AppKit
import CoreGraphics
import SwiftUI
import LumaCore

enum BlurEditorTool: String, CaseIterable, Identifiable {
    case smart
    case rectangle
    case brush

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return L10n.text("智能")
        case .rectangle: return L10n.text("框选")
        case .brush: return L10n.text("画笔")
        }
    }
}

enum BlurStyleKind: String, CaseIterable, Identifiable {
    case pixelate
    case gaussianBlur
    case crystallize
    case solid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pixelate: return L10n.text("马赛克")
        case .gaussianBlur: return L10n.text("高斯模糊")
        case .crystallize: return L10n.text("毛玻璃")
        case .solid: return L10n.text("纯色")
        }
    }

    init(style: RedactionStyle) {
        switch style {
        case .pixelate: self = .pixelate
        case .gaussianBlur: self = .gaussianBlur
        case .crystallize: self = .crystallize
        case .solid: self = .solid
        }
    }
}

struct SmartRedactionTarget: Identifiable, Equatable {
    let id: UUID
    let bounds: LumaCore.NormalizedRect
    let source: RedactionSource
    let label: String
    let priority: Int
}

@MainActor
final class BlurEditorWindowController: NSObject, NSWindowDelegate {
    private let assetStore: AssetStore
    private let resultActions: ResultActions
    private let onHistoryChanged: (() -> Void)?
    private let onPinAsset: ((CaptureAsset) -> Void)?
    private let onCompleted: ((CaptureAsset) -> Void)?
    var onClose: ((BlurEditorWindowController) -> Void)?
    private let viewModel = BlurEditorViewModel()

    private lazy var editorToolbar = BlurEditorToolbar(viewModel: viewModel)
    private var panel: BlurEditorPanel?
    private var asset: CaptureAsset?
    private var detectionTask: Task<Void, Never>?
    private var copyFeedbackTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?

    var activeAssetID: UUID? { panel?.isVisible == true ? asset?.id : nil }

    init(
        assetStore: AssetStore,
        resultActions: ResultActions,
        onHistoryChanged: (() -> Void)? = nil,
        onPinAsset: ((CaptureAsset) -> Void)? = nil,
        onCompleted: ((CaptureAsset) -> Void)? = nil
    ) {
        self.assetStore = assetStore
        self.resultActions = resultActions
        self.onHistoryChanged = onHistoryChanged
        self.onPinAsset = onPinAsset
        self.onCompleted = onCompleted
        super.init()

        viewModel.onCancel = { [weak self] in self?.close() }
        viewModel.onCopy = { [weak self] in self?.export(.copy) }
        viewModel.onSave = { [weak self] in self?.export(.save) }
        viewModel.onPin = { [weak self] in self?.export(.pin) }
        viewModel.onDone = { [weak self] in self?.export(.done) }
    }

    func show(asset: CaptureAsset) {
        self.asset = asset
        detectionTask?.cancel()
        copyFeedbackTask?.cancel()

        guard let url = asset.fileURL else {
            close()
            showError(title: L10n.text("无法编辑截图"), message: L10n.text("截图不存在或无法读取。"))
            return
        }

        let logicalSize = PinWindowSizing.logicalImageSize(
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            scale: asset.scale,
            fallback: CGSize(width: 640, height: 480)
        )

        viewModel.load(url: url) { [weak self] in
            guard let self else { return }
            close()
            showError(title: L10n.text("无法编辑截图"), message: L10n.text("截图不存在或无法读取。"))
        }

        let windowSize = fittedWindowSize(logicalImageSize: logicalSize)
        let panel = makePanelIfNeeded(initialSize: windowSize)
        panel.setFrame(centeredFrame(size: windowSize), display: true)
        panel.subtitle = "\(asset.pixelWidth) × \(asset.pixelHeight)"
        panel.alphaValue = 0

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panel.layoutIfNeeded()
        viewModel.guide.showOnce()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        let initialPreview = viewModel.previewTask
        viewModel.isDetecting = true
        detectionTask = Task { @MainActor [weak self] in
            await initialPreview?.value
            guard !Task.isCancelled, self?.viewModel.originalPreviewImage != nil else { return }
            do {
                let result = try await BlurPreviewDecoder.detect(url)
                guard !Task.isCancelled, let self else { return }
                self.viewModel.applyDetectionResult(result)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.viewModel.isDetecting = false
                self.viewModel.detectionError = error.localizedDescription
            }
        }
    }

    /// Reopening an asset from history must not replace an editor with unsaved marks.
    func canReplace(with id: UUID) -> Bool {
        guard let panel, let current = activeAssetID else { return true }
        if current == id || viewModel.isExporting {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return false
        }
        guard !viewModel.document.items.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("放弃当前打码并打开另一张截图？")
        alert.informativeText = L10n.text("当前的遮蔽尚未加入截图历史。点「取消」可返回编辑窗口，选择「完成」保存打码结果。")
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: L10n.text("放弃并打开")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else {
            panel.makeKeyAndOrderFront(nil)
            return false
        }
        return true
    }

    func close() {
        panel?.orderOut(nil)
        finishClosing()
    }

    func windowWillClose(_ notification: Notification) {
        finishClosing()
    }

    private func finishClosing() {
        viewModel.guide.dismiss()
        detectionTask?.cancel()
        copyFeedbackTask?.cancel()
        exportTask?.cancel()
        viewModel.releasePreview()
        let notify = onClose
        onClose = nil
        notify?(self)
    }

    // MARK: - Actions

    private enum ExportAction { case copy, save, pin, done }

    private func export(_ action: ExportAction) {
        guard let asset, !viewModel.isExporting else { return }
        let preview = viewModel.previewTask
        viewModel.isExporting = true
        let document = viewModel.document
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { viewModel.isExporting = false }
            // A shortcut immediately after a stroke must export that stroke.
            await preview?.value
            guard !Task.isCancelled else { return }
            guard viewModel.renderedPreviewImage != nil, viewModel.document.items == document.items else {
                showError(title: L10n.text("无法导出"), message: L10n.text("遮蔽预览失败，请撤销或调整遮蔽后重试。"))
                return
            }
            do {
                switch action {
                case .copy, .save:
                    let success = await resultActions.exportImage(asset, document: document,
                                                                 action: action == .copy ? .copy : .save)
                    guard success else { return }
                    if action == .copy && !Task.isCancelled { showCopyFeedback() }
                    guard !document.items.isEmpty else { return }
                    resultActions.protectRedactionSource(asset.id)
                    do {
                        try await assetStore.markRedactionSource(asset.id)
                        onHistoryChanged?()
                    } catch {
                        if !Task.isCancelled {
                            showError(title: L10n.text("打码图已导出，但无法标记历史原图"), message: error.localizedDescription)
                        }
                    }
                case .pin, .done:
                    try await RedactionRenderer.withExportedAsset(asset, document: document) { rendered in
                        let result = document.items.isEmpty ? asset : try await self.assetStore.register(rendered)
                        if !document.items.isEmpty { self.resultActions.protectRedactionSource(asset.id) }
                        try Task.checkCancellation()
                        self.close()
                        if action == .pin { self.onPinAsset?(result) } else { self.onCompleted?(result) }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { showError(title: L10n.text("导出失败"), message: error.localizedDescription) }
            }
        }
    }

    private func showCopyFeedback() {
        copyFeedbackTask?.cancel()
        viewModel.justCopied = true
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.viewModel.justCopied = false
        }
    }

    private func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Window Construction

    private func fittedWindowSize(logicalImageSize: CGSize) -> CGSize {
        let screen = screenUnderMouse()
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(900, visible.width * 0.82)
        let maxH = max(600, visible.height * 0.84)
        let chromeHeight: CGFloat = 190
        let chromeHorizontal: CGFloat = 64

        let availW = max(360, maxW - chromeHorizontal)
        let availH = max(260, maxH - chromeHeight)
        let imgW = max(1, logicalImageSize.width)
        let imgH = max(1, logicalImageSize.height)
        let scale = min(1.0, min(availW / imgW, availH / imgH))

        let targetW = max(860, min(maxW, (imgW * scale + chromeHorizontal).rounded()))
        let targetH = max(580, min(maxH, (imgH * scale + chromeHeight).rounded()))
        return CGSize(width: targetW, height: targetH)
    }

    private func centeredFrame(size: CGSize) -> CGRect {
        let visible = screenUnderMouse()?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGRect(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2).rounded(),
            width: size.width,
            height: size.height
        )
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func makePanelIfNeeded(initialSize: CGSize) -> BlurEditorPanel {
        if let panel { return panel }

        let rect = CGRect(origin: .zero, size: initialSize)
        let hostingView = BlurFirstMouseHostingView(rootView: BlurEditorRootView(viewModel: viewModel))
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = rect

        let panel = BlurEditorPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.text("智能模糊")
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.isOpaque = true
        panel.backgroundColor = .windowBackgroundColor
        panel.hasShadow = true
        panel.minSize = CGSize(width: 840, height: 540)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self

        panel.onKeyEvent = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }
        panel.onKeyUpEvent = { [weak self] event in
            if event.keyCode == 49 {
                self?.viewModel.isComparingOriginal = false
                return true
            }
            return false
        }

        panel.contentView = hostingView
        editorToolbar.install(on: panel)

        self.panel = panel
        return panel
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // Spacebar hold to compare original
        if event.keyCode == 49 && flags.isEmpty {
            if !event.isARepeat {
                viewModel.isComparingOriginal = true
            }
            return true
        }

        // Escape cancels
        if event.keyCode == 53 {
            close()
            return true
        }
        if viewModel.isExporting { return true }

        // Return / Enter commits
        if (event.keyCode == 36 || event.keyCode == 76) && flags.isEmpty {
            export(.done)
            return true
        }

        // Command shortcuts
        if flags == [.command] {
            switch chars {
            case "z":
                viewModel.undo()
                return true
            case "c":
                export(.copy)
                return true
            case "s":
                export(.save)
                return true
            case "p":
                export(.pin)
                return true
            case "w":
                close()
                return true
            case "=", "+":
                viewModel.zoomIn()
                return true
            case "-":
                viewModel.zoomOut()
                return true
            case "0":
                viewModel.resetZoom()
                return true
            default:
                break
            }
        }

        if flags == [.command, .shift], chars == "z" {
            viewModel.redo()
            return true
        }

        return false
    }
}

// MARK: - Custom Panel & First-Mouse Views

private final class BlurEditorPanel: NSPanel {
    var onKeyEvent: ((NSEvent) -> Bool)?
    var onKeyUpEvent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEvent?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event) != true {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if onKeyUpEvent?(event) != true {
            super.keyUp(with: event)
        }
    }
}

private final class BlurFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - ViewModel

@MainActor
final class BlurEditorViewModel: ObservableObject {
    let guide = FeatureGuide(.redaction)
    @Published var tool: BlurEditorTool = .smart
    @Published var styleKind: BlurStyleKind
    @Published var solidFill: SolidRedactionFill
    @Published var intensity: Double
    @Published var brushWidth: Double
    @Published var showSmartOverlays: Bool = true
    @Published var isDetecting: Bool = false
    @Published var detectionError: String?
    @Published var isExporting = false
    @Published var isComparingOriginal: Bool = false
    @Published var zoomScale: CGFloat = 1.0
    @Published var selectedItemID: UUID?
    @Published var document = RedactionDocument()
    @Published var smartTargets: [SmartRedactionTarget] = []
    // Keep actual preview pixels. An NSImage sized to the full document can
    // synthesize a full Retina representation when AppKit requests its cache.
    @Published private(set) var originalPreviewImage: CGImage?
    @Published private(set) var renderedPreviewImage: CGImage?
    @Published var justCopied: Bool = false

    @Published private(set) var isLoadingPreview = false
    @Published private(set) var isRenderingPreview = false
    @Published private(set) var detail: BlurPreviewRenderer.Detail?
    private(set) var previewTask: Task<Void, Never>?
    private(set) var detailTask: Task<Void, Never>?
    private(set) var previewSession = UUID()
    private let decoder = BlurPreviewDecoder()
    private var renderer = BlurPreviewRenderer()
    private var previewURL: URL?
    private(set) var sourceSize = CGSize.zero
    private var requestedRegion: BlurPreviewRegion?
    private var preSliderDragDocument: RedactionDocument?
    private var isSyncingSelectionUI = false

    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onPin: (() -> Void)?
    var onDone: (() -> Void)?

    init() {
        let saved = RedactionSettings.load()
        self.styleKind = BlurStyleKind(style: saved.recentStyle)
        if case let .solid(fill) = saved.recentStyle {
            self.solidFill = fill
        } else {
            self.solidFill = saved.solidFill
        }
        self.intensity = saved.intensity
        self.brushWidth = saved.brushWidth
    }

    var activeStyle: RedactionStyle {
        switch styleKind {
        case .pixelate: return .pixelate
        case .gaussianBlur: return .gaussianBlur
        case .crystallize: return .crystallize
        case .solid: return .solid(solidFill)
        }
    }

    var sensitiveTargets: [SmartRedactionTarget] {
        smartTargets.filter {
            if case .smartSensitive = $0.source { return true }
            return false
        }
    }

    var barcodeTargets: [SmartRedactionTarget] {
        smartTargets.filter { $0.source == .smartBarcode }
    }

    var faceTargets: [SmartRedactionTarget] {
        smartTargets.filter { $0.source == .smartFace }
    }

    var textLineTargets: [SmartRedactionTarget] {
        smartTargets.filter { $0.source == .smartTextLine }
    }

    var isSensitiveActive: Bool {
        document.items.contains {
            if case .smartSensitive = $0.source { return true }
            return false
        }
    }

    var isBarcodeActive: Bool {
        document.items.contains { $0.source == .smartBarcode }
    }

    var isFaceActive: Bool {
        document.items.contains { $0.source == .smartFace }
    }

    func load(url: URL, onFailure: @escaping () -> Void) {
        releasePreview()
        let saved = RedactionSettings.load()
        isSyncingSelectionUI = true
        styleKind = BlurStyleKind(style: saved.recentStyle)
        if case let .solid(fill) = saved.recentStyle {
            solidFill = fill
        } else {
            solidFill = saved.solidFill
        }
        intensity = saved.intensity
        brushWidth = saved.brushWidth
        isSyncingSelectionUI = false

        tool = .smart
        showSmartOverlays = true
        isComparingOriginal = false
        zoomScale = 1.0
        selectedItemID = nil
        justCopied = false
        document = RedactionDocument()
        smartTargets = []
        detectionError = nil

        preSliderDragDocument = nil
        previewURL = url
        isLoadingPreview = true
        previewTask = Task { [weak self, decoder] in
            do {
                let thumbnail = try await decoder.load(url)
                guard !Task.isCancelled, let self else { return }
                sourceSize = thumbnail.sourceSize
                originalPreviewImage = thumbnail.image
                renderedPreviewImage = thumbnail.image
                isLoadingPreview = false
                previewTask = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                isLoadingPreview = false
                previewTask = nil
                onFailure()
            }
        }
    }

    func releasePreview() {
        previewSession = UUID()
        previewTask?.cancel()
        previewTask = nil
        resetDetail()
        previewURL = nil
        sourceSize = .zero
        originalPreviewImage = nil
        renderedPreviewImage = nil
        renderer = BlurPreviewRenderer()
        isLoadingPreview = false
        isRenderingPreview = false
    }

    private func resetDetail() {
        detailTask?.cancel()
        detailTask = nil
        requestedRegion = nil
        detail = nil
    }

    func requestDetail(imageRect: CGRect, viewport: CGRect, backingScale: CGFloat) {
        guard let previewURL, renderedPreviewImage != nil, !isComparingOriginal else { return }
        let region = BlurPreviewRegion(imageRect: imageRect, viewport: viewport, backingScale: backingScale,
                                       source: sourceSize)
        guard requestedRegion != region else { return }
        detailTask?.cancel()
        requestedRegion = region
        let items = document.items
        detailTask = Task { [weak self, decoder, renderer] in
            guard !Task.isCancelled else { return }
            guard let region else {
                self?.detail = nil
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(140))
                let thumbnail = try await decoder.load(previewURL, maxEdge: region.maxEdge)
                let tile = try await renderer.detail(thumbnail.image, region: region, items: items)
                guard !Task.isCancelled else { return }
                self?.detail = tile
            } catch {
                // Keep the already masked base if higher resolution is unavailable.
                if !Task.isCancelled { self?.detail = nil }
            }
        }
    }

    func applyDetectionResult(_ result: SmartRedactionDetectionResult) {
        var built: [SmartRedactionTarget] = []

        for line in result.textLines {
            for sensitive in line.sensitiveMatches {
                built.append(SmartRedactionTarget(
                    id: sensitive.id,
                    bounds: sensitive.bounds,
                    source: .smartSensitive(sensitive.category),
                    label: sensitive.category.displayName,
                    priority: 40
                ))
            }
        }
        for rect in result.barcodes {
            built.append(SmartRedactionTarget(
                id: UUID(),
                bounds: rect,
                source: .smartBarcode,
                label: L10n.text("二维码"),
                priority: 30
            ))
        }
        for rect in result.faces {
            built.append(SmartRedactionTarget(
                id: UUID(),
                bounds: rect,
                source: .smartFace,
                label: L10n.text("人脸"),
                priority: 25
            ))
        }
        for line in result.textLines {
            built.append(SmartRedactionTarget(
                id: line.id,
                bounds: line.bounds,
                source: .smartTextLine,
                label: L10n.text("文字"),
                priority: 10
            ))
        }

        smartTargets = built
        isDetecting = false
    }

    func persistSettings() {
        RedactionSettings(
            recentStyle: activeStyle,
            intensity: intensity,
            brushWidth: brushWidth,
            solidFill: solidFill
        ).save()
    }

    func selectStyleKind(_ kind: BlurStyleKind) {
        styleKind = kind
        persistSettings()
        if !isSyncingSelectionUI, let id = selectedItemID {
            var copy = document
            copy.setStyle(activeStyle, for: id)
            commitDocument(copy)
        }
    }

    func selectSolidFill(_ fill: SolidRedactionFill) {
        solidFill = fill
        styleKind = .solid
        persistSettings()
        if !isSyncingSelectionUI, let id = selectedItemID {
            var copy = document
            copy.setStyle(.solid(fill), for: id)
            commitDocument(copy)
        }
    }

    func handleIntensityEditingChanged(_ editing: Bool) {
        if editing {
            preSliderDragDocument = document
        } else {
            preSliderDragDocument = nil
            persistSettings()
        }
    }

    func updateIntensity(_ value: Double) {
        intensity = min(1, max(0, value))
        guard !isSyncingSelectionUI else { return }
        if let id = selectedItemID {
            var base = preSliderDragDocument ?? document
            base.setIntensity(intensity, for: id)
            commitDocument(base)
        } else if preSliderDragDocument == nil {
            persistSettings()
        }
    }

    func updateBrushWidth(_ value: Double) {
        brushWidth = min(0.08, max(0.008, value))
        persistSettings()
    }

    func selectItem(_ id: UUID?) {
        selectedItemID = id
        guard let id, let item = document.item(id: id) else { return }
        isSyncingSelectionUI = true
        styleKind = BlurStyleKind(style: item.style)
        if case let .solid(fill) = item.style {
            solidFill = fill
        }
        intensity = item.intensity
        isSyncingSelectionUI = false
    }

    func addManualRect(_ rect: LumaCore.NormalizedRect) {
        var copy = document
        let item = copy.add(
            geometry: .rect(rect),
            style: activeStyle,
            intensity: intensity,
            source: .manual
        )
        commitDocument(copy)
        selectItem(item.id)
    }

    func addBrushStroke(_ points: [NormalizedPoint]) {
        guard points.isEmpty == false else { return }
        var copy = document
        let item = copy.add(
            geometry: .stroke(points: points, normalizedWidth: brushWidth),
            style: activeStyle,
            intensity: intensity,
            source: .manual
        )
        commitDocument(copy)
        selectedItemID = item.id
    }

    func updateRectGeometry(
        id: UUID,
        to rect: LumaCore.NormalizedRect,
        baseDocument: RedactionDocument
    ) {
        var copy = baseDocument
        copy.resizeRect(id: id, to: rect)
        commitDocument(copy)
    }

    func toggleSmartTarget(_ target: SmartRedactionTarget) {
        var copy = document
        if copy.item(id: target.id) != nil {
            _ = copy.remove(id: target.id)
            if selectedItemID == target.id {
                selectedItemID = nil
            }
        } else {
            copy.add(RedactionItem(
                id: target.id,
                geometry: .rect(target.bounds),
                style: activeStyle,
                intensity: intensity,
                source: target.source,
                label: target.label
            ))
            selectedItemID = target.id
        }
        commitDocument(copy)
    }

    func toggleAllSensitive() {
        let targets = sensitiveTargets
        guard targets.isEmpty == false else { return }
        var copy = document
        if isSensitiveActive {
            copy.removeAll {
                if case .smartSensitive = $0.source { return true }
                return false
            }
            if let sel = selectedItemID, copy.item(id: sel) == nil {
                selectedItemID = nil
            }
        } else {
            let existingIDs = Set(copy.items.map(\.id))
            let items = targets.compactMap { target -> RedactionItem? in
                guard !existingIDs.contains(target.id) else { return nil }
                return RedactionItem(
                    id: target.id,
                    geometry: .rect(target.bounds),
                    style: activeStyle,
                    intensity: intensity,
                    source: target.source,
                    label: target.label
                )
            }
            copy.addAll(items)
        }
        commitDocument(copy)
    }

    func toggleAllBarcodes() {
        let targets = barcodeTargets
        guard targets.isEmpty == false else { return }
        var copy = document
        if isBarcodeActive {
            copy.removeAll(source: .smartBarcode)
            if let sel = selectedItemID, copy.item(id: sel) == nil {
                selectedItemID = nil
            }
        } else {
            let existingIDs = Set(copy.items.map(\.id))
            let items = targets.compactMap { target -> RedactionItem? in
                guard !existingIDs.contains(target.id) else { return nil }
                return RedactionItem(
                    id: target.id,
                    geometry: .rect(target.bounds),
                    style: activeStyle,
                    intensity: intensity,
                    source: .smartBarcode,
                    label: target.label
                )
            }
            copy.addAll(items)
        }
        commitDocument(copy)
    }

    func toggleAllFaces() {
        let targets = faceTargets
        guard targets.isEmpty == false else { return }
        var copy = document
        if isFaceActive {
            copy.removeAll(source: .smartFace)
            if let sel = selectedItemID, copy.item(id: sel) == nil {
                selectedItemID = nil
            }
        } else {
            let existingIDs = Set(copy.items.map(\.id))
            let items = targets.compactMap { target -> RedactionItem? in
                guard !existingIDs.contains(target.id) else { return nil }
                return RedactionItem(
                    id: target.id,
                    geometry: .rect(target.bounds),
                    style: activeStyle,
                    intensity: intensity,
                    source: .smartFace,
                    label: target.label
                )
            }
            copy.addAll(items)
        }
        commitDocument(copy)
    }

    func deleteSelected() {
        guard let id = selectedItemID else { return }
        var copy = document
        _ = copy.remove(id: id)
        selectedItemID = nil
        commitDocument(copy)
    }

    func undo() {
        var copy = document
        copy.undo()
        if let sel = selectedItemID, copy.item(id: sel) == nil {
            selectedItemID = nil
        }
        commitDocument(copy)
    }

    func redo() {
        var copy = document
        copy.redo()
        commitDocument(copy)
    }

    func clearAll() {
        var copy = document
        copy.clear()
        selectedItemID = nil
        commitDocument(copy)
    }

    func zoomIn() {
        zoomScale = min(4.0, (zoomScale * 1.25 * 20).rounded() / 20)
    }

    func zoomOut() {
        zoomScale = max(0.25, (zoomScale / 1.25 * 20).rounded() / 20)
    }

    func resetZoom() {
        zoomScale = 1.0
    }

    private func commitDocument(_ newDoc: RedactionDocument) {
        document = newDoc
        guard let base = originalPreviewImage else { return }
        resetDetail()
        previewTask?.cancel()
        previewTask = nil
        let items = newDoc.items
        if items.isEmpty {
            isRenderingPreview = false
            renderedPreviewImage = originalPreviewImage
            return
        }
        // Invalid until this exact document has rendered. The canvas draws
        // opaque temporary masks while rapid edits coalesce into the last one.
        isRenderingPreview = true
        renderedPreviewImage = nil
        previewTask = Task { [weak self, renderer] in
            do {
                try await Task.sleep(for: .milliseconds(35))
                let rendered = try await renderer.render(base, items: items)
                guard !Task.isCancelled, let self else { return }
                renderedPreviewImage = rendered
                isRenderingPreview = false
                previewTask = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                isRenderingPreview = false
                previewTask = nil
            }
        }
    }
}

// MARK: - SwiftUI Native macOS 26 Liquid Glass Root View

private struct BlurEditorRootView: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var topGlassNamespace
    @Namespace private var smartGlassNamespace
    @Namespace private var bottomGlassNamespace

    var body: some View {
        ZStack {
            // Full-bleed interactive canvas so floating Liquid Glass chrome refracts the image
            canvasStage
                .ignoresSafeArea()

            VStack(spacing: 0) {
                recognitionBar
                    .guideTarget(.recognition, in: viewModel.guide)

                if viewModel.isLoadingPreview {
                    ProgressView(L10n.text("正在载入截图…")).frame(maxHeight: .infinity)
                } else if !viewModel.isRenderingPreview && viewModel.renderedPreviewImage == nil {
                    Text(L10n.text("遮蔽预览失败，已阻止导出。请撤销后重试。"))
                        .padding(8).background(.regularMaterial, in: Capsule())
                }

                Spacer(minLength: 0)

                bottomFloatingDock
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: viewModel.isDetecting)
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: viewModel.isComparingOriginal)
            .animation(.snappy(duration: 0.22), value: viewModel.justCopied)
        }
        .allowsHitTesting(!viewModel.isExporting)
        .overlay {
            if viewModel.isExporting {
                ProgressView(L10n.text("正在导出…")).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recognitionBar: some View {
        LiquidGlassContainerBox(spacing: 8) {
            HStack(spacing: 8) {
                if viewModel.isDetecting {
                    HStack(spacing: 7) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .symbolEffect(.pulse)
                        Text(L10n.text("正在智能识别…"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .modifier(LiquidGlassSurfaceModifier(
                        tint: nil,
                        interactive: false,
                        glassID: "smartRecognition",
                        namespace: smartGlassNamespace
                    ))
                } else if let error = viewModel.detectionError {
                    Label(L10n.text("智能识别失败，请手动遮蔽"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).help(error)
                } else {
                    let detectedCount = viewModel.textLineTargets.count
                        + viewModel.barcodeTargets.count
                        + viewModel.faceTargets.count
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            viewModel.showSmartOverlays.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: viewModel.showSmartOverlays ? "sparkles" : "eye.slash")
                                .font(.system(size: 11, weight: .medium))
                                .contentTransition(.symbolEffect(.replace))
                            Text(L10n.text("智能识别"))
                                .font(.system(size: 11.5, weight: .medium))
                            Text("\(detectedCount)")
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(viewModel.showSmartOverlays ? .primary : .secondary)
                    }
                    .modifier(NativeGlassButtonModifier(
                        tint: viewModel.showSmartOverlays ? Color.accentColor.opacity(0.28) : nil
                    ))
                    .help(L10n.text("显示或隐藏智能识别框（单击识别框直接遮蔽或取消）"))
                }

                Spacer(minLength: 8)

                BlurEditorToolHint(tool: viewModel.tool, namespace: smartGlassNamespace)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                FeatureGuideButton(guide: viewModel.guide)
            }
        }
        .overlay {
            if viewModel.isComparingOriginal && viewModel.originalPreviewImage != nil {
                compareOriginalPill
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private var compareOriginalPill: some View {
        Label(L10n.text("原图对比 · 松开恢复"), systemImage: "eye.fill")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .modifier(LiquidGlassSurfaceModifier(
                tint: Color.accentColor.opacity(0.25),
                interactive: false,
                glassID: "compareBanner",
                namespace: topGlassNamespace
            ))
            .allowsHitTesting(false)
    }

    private var canvasStage: some View {
        BlurCanvasRepresentable(viewModel: viewModel)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(colorScheme == .dark ? Color(white: 0.08) : Color(white: 0.93))
    }

    private var bottomFloatingDock: some View {
        LiquidGlassContainerBox(spacing: 10) {
            HStack(spacing: 10) {
                // Left floating Liquid Glass capsules: history + compare + zoom
                HStack(spacing: 2) {
                    GlassDockIconButton(
                        icon: "arrow.uturn.backward",
                        tooltip: L10n.text("撤销 (⌘Z)"),
                        disabled: !viewModel.document.canUndo
                    ) {
                        viewModel.undo()
                    }
                    GlassDockIconButton(
                        icon: "arrow.uturn.forward",
                        tooltip: L10n.text("重做 (⇧⌘Z)"),
                        disabled: !viewModel.document.canRedo
                    ) {
                        viewModel.redo()
                    }
                    GlassDockIconButton(
                        icon: "xmark.bin",
                        tooltip: L10n.text("清空所有遮蔽"),
                        disabled: viewModel.document.items.isEmpty
                    ) {
                        viewModel.clearAll()
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 34)
                .modifier(LiquidGlassSurfaceModifier(
                    tint: nil,
                    interactive: true,
                    glassID: "historyCluster",
                    namespace: bottomGlassNamespace
                ))
                .guideTarget(.undo, in: viewModel.guide)

                // Press-and-hold Original Compare Glass Pill
                HStack(spacing: 5) {
                    Image(systemName: viewModel.isComparingOriginal ? "eye.fill" : "eye")
                        .font(.system(size: 12, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    Text(L10n.text("原图"))
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(viewModel.isComparingOriginal ? Color.accentColor : .primary)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .modifier(LiquidGlassSurfaceModifier(
                    tint: viewModel.isComparingOriginal ? Color.accentColor.opacity(0.32) : nil,
                    interactive: true,
                    glassID: "compareCluster",
                    namespace: bottomGlassNamespace
                ))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in viewModel.isComparingOriginal = true }
                        .onEnded { _ in viewModel.isComparingOriginal = false }
                )
                .help(L10n.text("按住查看无码原图 (空格键)"))
                .guideTarget(.compare, in: viewModel.guide)

                // Zoom Glass Capsule
                HStack(spacing: 2) {
                    GlassDockIconButton(
                        icon: "minus.magnifyingglass",
                        tooltip: L10n.text("缩小 (⌘-)"),
                        disabled: viewModel.zoomScale <= 0.25
                    ) {
                        withAnimation(.snappy(duration: 0.18)) { viewModel.zoomOut() }
                    }
                    Button {
                        withAnimation(.snappy(duration: 0.20)) { viewModel.resetZoom() }
                    } label: {
                        Text("\(Int((viewModel.zoomScale * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 42, minHeight: 28)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text("适应窗口 (⌘0)"))
                    GlassDockIconButton(
                        icon: "plus.magnifyingglass",
                        tooltip: L10n.text("放大 (⌘+)"),
                        disabled: viewModel.zoomScale >= 4.0
                    ) {
                        withAnimation(.snappy(duration: 0.18)) { viewModel.zoomIn() }
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 34)
                .modifier(LiquidGlassSurfaceModifier(
                    tint: nil,
                    interactive: true,
                    glassID: "zoomCluster",
                    namespace: bottomGlassNamespace
                ))
                .guideTarget(.zoom, in: viewModel.guide)

                Spacer(minLength: 8)

                // Right native Apple Liquid Glass Action Buttons
                HStack(spacing: 7) {
                    Button(L10n.text("取消")) {
                        viewModel.onCancel?()
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))

                    Button {
                        viewModel.onPin?()
                    } label: {
                        Label(L10n.text("贴图"), systemImage: "pin")
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))
                    .help(L10n.text("直接贴图 (⌘P)"))

                    Button {
                        viewModel.onSave?()
                    } label: {
                        Label(L10n.text("保存"), systemImage: "square.and.arrow.down")
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))
                    .help(L10n.text("保存位置 (⌘S)"))

                    Button {
                        viewModel.onCopy?()
                    } label: {
                        Label(
                            viewModel.justCopied ? L10n.text("已复制") : L10n.text("复制"),
                            systemImage: viewModel.justCopied ? "checkmark" : "doc.on.doc"
                        )
                        .contentTransition(.symbolEffect(.replace))
                    }
                    .modifier(NativeGlassButtonModifier(tint: viewModel.justCopied ? .green.opacity(0.62) : nil))
                    .help(L10n.text("复制结果 (⌘C)"))

                    Button {
                        viewModel.onDone?()
                    } label: {
                        Label(L10n.text("完成"), systemImage: "checkmark")
                            .fontWeight(.semibold)
                    }
                    .modifier(NativeGlassButtonModifier(tint: .accentColor.opacity(0.62)))
                    .help(L10n.text("保存更改并返回预览 (Return)"))
                }
                .controlSize(.large)
                .guideTarget(.actions, in: viewModel.guide)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}

struct BlurEditorToolHint: View {
    let tool: BlurEditorTool
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Keep the glass alive while the old and new labels fade on either side of the resize.
        ZStack(alignment: .trailing) {
            Text(hintText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .id(tool)
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity.animation(.easeInOut(duration: 0.10).delay(0.14)),
                    removal: .opacity.animation(.easeOut(duration: 0.08))
                ))
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .clipped()
        .modifier(LiquidGlassSurfaceModifier(
            tint: nil,
            interactive: false,
            glassID: "hintPill",
            namespace: namespace
        ))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16).delay(0.03), value: tool)
    }

    private var hintText: String {
        switch tool {
        case .smart:
            return L10n.text("单击文字/敏感项打码 · 空白拖拽画框 · 空格看原图")
        case .rectangle:
            return L10n.text("拖拽框选 · 点选可移动/缩放 · ⌘Z 撤销")
        case .brush:
            return L10n.text("按住涂抹任意区域 · ⌘Z 撤销")
        }
    }
}

// MARK: - Official Apple Liquid Glass Helpers (macOS 26+ with macOS 14-15 Material Fallback)

private struct LiquidGlassContainerBox<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private struct LiquidGlassSurfaceModifier: ViewModifier {
    let tint: Color?
    let interactive: Bool
    let glassID: String?
    let namespace: Namespace.ID
    var materialize: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let base: Glass = {
                var g = Glass.regular
                if let tint { g = g.tint(tint) }
                if interactive { g = g.interactive() }
                return g
            }()
            if let glassID {
                content
                    .glassEffect(base, in: .capsule)
                    .glassEffectID(glassID, in: namespace)
                    .glassEffectTransition(materialize ? .materialize : .matchedGeometry)
            } else {
                content
                    .glassEffect(base, in: .capsule)
            }
        } else {
            content
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Capsule()
                                .fill((tint ?? .clear).opacity(0.20))
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08),
                            lineWidth: 0.6
                        )
                )
        }
    }
}

private struct NativeGlassButtonModifier: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.1, *) {
            if let tint {
                content
                    .buttonStyle(.glass(.regular.tint(tint)))
                    .buttonBorderShape(.capsule)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        } else if #available(macOS 26.0, *) {
            if let tint {
                content
                    .buttonStyle(.glass)
                    .tint(tint)
                    .buttonBorderShape(.capsule)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        } else {
            if tint != nil {
                content
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
            }
        }
    }
}

private struct GlassDockIconButton: View {
    let icon: String
    let tooltip: String
    let disabled: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.38) : .primary)
                .frame(width: 28, height: 28)
                .background(
                    Circle()
                        .fill(hovered && !disabled ? Color.primary.opacity(0.10) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(tooltip)
    }
}

// MARK: - Interactive AppKit Canvas (WYSIWYG Preview + Smart Tap + Rect Move/Resize + Brush)

private struct BlurCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var viewModel: BlurEditorViewModel

    func makeNSView(context: Context) -> BlurEditorCanvasView {
        let view = BlurEditorCanvasView()
        view.viewModel = viewModel
        return view
    }

    func updateNSView(_ nsView: BlurEditorCanvasView, context: Context) {
        nsView.viewModel = viewModel
        nsView.syncFromViewModel()
    }
}

@MainActor
private final class BlurEditorCanvasView: NSView {
    weak var viewModel: BlurEditorViewModel?

    private enum DragMode {
        case none
        case createRect(start: CGPoint, current: CGPoint)
        case moveRect(itemID: UUID, startPoint: CGPoint, initialRect: LumaCore.NormalizedRect, baseDoc: RedactionDocument)
        case resizeRect(itemID: UUID, handle: CornerHandle, initialRect: LumaCore.NormalizedRect, baseDoc: RedactionDocument)
        case brushStroke
    }

    private enum CornerHandle: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private var dragMode: DragMode = .none
    // Keep a single mutable buffer while dragging. Extracting an associated
    // array from DragMode before appending would copy every point on each move.
    private var strokePoints: [NormalizedPoint] = []
    private var hoveredTarget: SmartRedactionTarget?
    private var panOffset: CGPoint = .zero
    private var lastZoomScale: CGFloat = 1.0
    private var previewSession: UUID?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncFromViewModel() {
        if previewSession != viewModel?.previewSession {
            previewSession = viewModel?.previewSession
            dragMode = .none
            strokePoints = []
            panOffset = .zero
            hoveredTarget = nil
        }
        let currentZoom = viewModel?.zoomScale ?? 1.0
        if currentZoom <= 1.0 && lastZoomScale > 1.0 {
            panOffset = .zero
        }
        lastZoomScale = currentZoom
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
        super.updateTrackingAreas()
    }

    // MARK: - Coordinate Mapping

    private var displayImage: CGImage? {
        guard let vm = viewModel else { return nil }
        if vm.isComparingOriginal || vm.isRenderingPreview { return vm.originalPreviewImage }
        return vm.renderedPreviewImage
    }

    private var imageRect: CGRect {
        guard displayImage != nil, let size = viewModel?.sourceSize, size.width > 0, size.height > 0 else {
            return .zero
        }
        // Leave breathing room for the floating Liquid Glass header and footer at 100% fit,
        // while allowing zoomed/panned content to glide smoothly underneath the glass chrome.
        let topInset: CGFloat = 96
        let bottomInset: CGFloat = 66
        let sideInset: CGFloat = 24
        let safeRect = CGRect(
            x: bounds.minX + sideInset,
            y: bounds.minY + bottomInset,
            width: max(1, bounds.width - sideInset * 2),
            height: max(1, bounds.height - topInset - bottomInset)
        )

        let fitScale = min(safeRect.width / size.width, safeRect.height / size.height)
        let zoom = viewModel?.zoomScale ?? 1.0
        let finalW = size.width * fitScale * zoom
        let finalH = size.height * fitScale * zoom
        return CGRect(
            x: safeRect.midX - finalW / 2 + panOffset.x,
            y: safeRect.midY - finalH / 2 + panOffset.y,
            width: finalW,
            height: finalH
        )
    }

    private func viewRect(for norm: LumaCore.NormalizedRect, in imgRect: CGRect) -> CGRect {
        CGRect(
            x: imgRect.minX + norm.x * imgRect.width,
            y: imgRect.maxY - (norm.y + norm.height) * imgRect.height,
            width: norm.width * imgRect.width,
            height: norm.height * imgRect.height
        )
    }

    private func viewPoint(for norm: NormalizedPoint, in imgRect: CGRect) -> CGPoint {
        CGPoint(
            x: imgRect.minX + norm.x * imgRect.width,
            y: imgRect.maxY - norm.y * imgRect.height
        )
    }

    private func normalizedPoint(for viewPt: CGPoint, in imgRect: CGRect) -> NormalizedPoint {
        guard imgRect.width > 0, imgRect.height > 0 else { return NormalizedPoint(x: 0, y: 0) }
        return NormalizedPoint(
            x: (viewPt.x - imgRect.minX) / imgRect.width,
            y: (imgRect.maxY - viewPt.y) / imgRect.height
        )
    }

    private func normalizedRect(from viewRect: CGRect, in imgRect: CGRect) -> LumaCore.NormalizedRect {
        let clipped = viewRect.intersection(imgRect)
        guard clipped.width > 0, clipped.height > 0, imgRect.width > 0, imgRect.height > 0 else {
            return LumaCore.NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        }
        return LumaCore.NormalizedRect(
            x: (clipped.minX - imgRect.minX) / imgRect.width,
            y: (imgRect.maxY - clipped.maxY) / imgRect.height,
            width: clipped.width / imgRect.width,
            height: clipped.height / imgRect.height
        )
    }

    private func handleRects(for rect: CGRect) -> [(CornerHandle, CGRect)] {
        let size: CGFloat = 9
        let half = size / 2
        return [
            (.topLeft, CGRect(x: rect.minX - half, y: rect.maxY - half, width: size, height: size)),
            (.topRight, CGRect(x: rect.maxX - half, y: rect.maxY - half, width: size, height: size)),
            (.bottomLeft, CGRect(x: rect.minX - half, y: rect.minY - half, width: size, height: size)),
            (.bottomRight, CGRect(x: rect.maxX - half, y: rect.minY - half, width: size, height: size))
        ]
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let vm = viewModel, let image = displayImage, let context = NSGraphicsContext.current?.cgContext else { return }
        let imgRect = imageRect
        guard imgRect.width > 0, imgRect.height > 0 else { return }

        // Soft shadow behind screenshot
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowBlurRadius = 18
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.set()
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: imgRect, xRadius: 4, yRadius: 4).fill()
        NSGraphicsContext.restoreGraphicsState()

        // Draw live WYSIWYG blurred image (or original when holding Space)
        context.draw(image, in: imgRect)

        if !vm.isComparingOriginal {
            if vm.isRenderingPreview {
                BlurPendingMask.draw(vm.document.items, in: imgRect, context: context)
            } else {
                vm.requestDetail(imageRect: imgRect, viewport: visibleRect,
                                 backingScale: window?.backingScaleFactor ?? 1)
                if let tile = vm.detail {
                    context.draw(tile.image, in: viewRect(for: tile.bounds, in: imgRect))
                }
            }
        }

        // Subtle outer border
        NSColor.separatorColor.withAlphaComponent(0.4).setStroke()
        let border = NSBezierPath(rect: imgRect)
        border.lineWidth = 1
        border.stroke()

        if vm.isComparingOriginal {
            return
        }

        // Smart detection overlays
        if vm.showSmartOverlays {
            let activeIDs = Set(vm.document.items.map(\.id))
            for target in vm.smartTargets {
                let isRedacted = activeIDs.contains(target.id)
                let isHovered = hoveredTarget?.id == target.id
                // Only show unredacted boxes unless hovered
                guard !isRedacted || isHovered else { continue }
                drawSmartOverlay(target: target, isRedacted: isRedacted, isHovered: isHovered, imgRect: imgRect)
            }
        } else if let hovered = hoveredTarget {
            let activeIDs = Set(vm.document.items.map(\.id))
            drawSmartOverlay(
                target: hovered,
                isRedacted: activeIDs.contains(hovered.id),
                isHovered: true,
                imgRect: imgRect
            )
        }

        // Selected redaction item outline + resize handles
        if let selectedID = vm.selectedItemID,
           let item = vm.document.item(id: selectedID),
           case let .rect(normRect) = item.geometry {
            let r = viewRect(for: normRect, in: imgRect)
            NSColor.controlAccentColor.setStroke()
            let selPath = NSBezierPath(rect: r)
            selPath.lineWidth = 2
            selPath.stroke()

            for (_, handleRect) in handleRects(for: r) {
                NSColor.white.setFill()
                NSColor.controlAccentColor.setStroke()
                let circle = NSBezierPath(ovalIn: handleRect)
                circle.fill()
                circle.lineWidth = 1.6
                circle.stroke()
            }
        }

        // Active in-progress drag preview
        switch dragMode {
        case let .createRect(start, current):
            let r = CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y)
            ).intersection(imgRect)
            if r.width > 1, r.height > 1 {
                NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
                r.fill()
                NSColor.controlAccentColor.setStroke()
                let path = NSBezierPath(rect: r)
                path.lineWidth = 1.8
                path.setLineDash([5, 3], count: 2, phase: 0)
                path.stroke()
            }

        case .brushStroke:
            let points = strokePoints
            guard points.isEmpty == false else { break }
            let lineWidth = max(3, CGFloat(vm.brushWidth) * min(imgRect.width, imgRect.height))
            let path = NSBezierPath()
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = lineWidth
            let first = viewPoint(for: points[0], in: imgRect)
            path.move(to: first)
            if points.count == 1 {
                path.line(to: CGPoint(x: first.x + 0.5, y: first.y))
            } else {
                for pt in points.dropFirst() {
                    path.line(to: viewPoint(for: pt, in: imgRect))
                }
            }
            NSColor.controlAccentColor.withAlphaComponent(0.45).setStroke()
            path.stroke()

        case .none, .moveRect, .resizeRect:
            break
        }
    }

    private func drawSmartOverlay(
        target: SmartRedactionTarget,
        isRedacted: Bool,
        isHovered: Bool,
        imgRect: CGRect
    ) {
        let r = viewRect(for: target.bounds, in: imgRect)
        guard r.width >= 2, r.height >= 2 else { return }

        let accent: NSColor
        switch target.source {
        case .smartSensitive: accent = .systemOrange
        case .smartBarcode: accent = .systemPurple
        case .smartFace: accent = .systemGreen
        case .smartTextLine: accent = .systemBlue
        case .manual: accent = .controlAccentColor
        }

        if isHovered {
            accent.withAlphaComponent(0.20).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            accent.withAlphaComponent(0.95).setStroke()
            let path = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
            path.lineWidth = 1.6
            path.stroke()

            let tagText = "\(isRedacted ? L10n.text("点击取消") : L10n.text("点击遮蔽")) · \(target.label)"
            drawFloatingTag(text: tagText, above: r, backgroundColor: accent)
        } else {
            let strokeAlpha: CGFloat
            switch target.source {
            case .smartSensitive: strokeAlpha = 0.72
            case .smartBarcode, .smartFace: strokeAlpha = 0.65
            case .smartTextLine: strokeAlpha = 0.28
            case .manual: strokeAlpha = 0.3
            }
            accent.withAlphaComponent(strokeAlpha).setStroke()
            let path = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
            path.lineWidth = target.source == .smartTextLine ? 0.9 : 1.3
            path.setLineDash([3, 2], count: 2, phase: 0)
            path.stroke()
        }
    }

    private func drawFloatingTag(text: String, above rect: CGRect, backgroundColor: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 7
        let padY: CGFloat = 3
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2

        let preferredY = rect.maxY + 4
        let pillY = (preferredY + pillH <= bounds.maxY - 6) ? preferredY : max(6, rect.minY - pillH - 4)
        let pillX = min(max(6, rect.minX), max(6, bounds.maxX - pillW - 6))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        backgroundColor.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(
            in: CGRect(x: pillX + padX, y: pillY + padY, width: textSize.width, height: textSize.height),
            withAttributes: attrs
        )
    }

    // MARK: - Hit Testing

    private func hitSmartTarget(at point: CGPoint, in imgRect: CGRect) -> SmartRedactionTarget? {
        guard let vm = viewModel, vm.tool == .smart else { return nil }
        var best: SmartRedactionTarget?
        var bestArea = Double.infinity
        for target in vm.smartTargets {
            let r = viewRect(for: target.bounds, in: imgRect).insetBy(dx: -2, dy: -2)
            guard r.contains(point) else { continue }
            let area = Double(r.width * r.height)
            if let current = best {
                if target.priority > current.priority || (target.priority == current.priority && area < bestArea) {
                    best = target
                    bestArea = area
                }
            } else {
                best = target
                bestArea = area
            }
        }
        return best
    }

    private func hitSelectedHandle(at point: CGPoint, in imgRect: CGRect) -> (UUID, CornerHandle, LumaCore.NormalizedRect)? {
        guard let vm = viewModel,
              let selectedID = vm.selectedItemID,
              let item = vm.document.item(id: selectedID),
              case let .rect(normRect) = item.geometry else {
            return nil
        }
        let r = viewRect(for: normRect, in: imgRect)
        for (handle, hRect) in handleRects(for: r) {
            if hRect.insetBy(dx: -4, dy: -4).contains(point) {
                return (selectedID, handle, normRect)
            }
        }
        return nil
    }

    private func hitExistingRectItem(at point: CGPoint, in imgRect: CGRect) -> (UUID, LumaCore.NormalizedRect)? {
        guard let vm = viewModel else { return nil }
        for item in vm.document.items.reversed() {
            guard case let .rect(normRect) = item.geometry else { continue }
            let r = viewRect(for: normRect, in: imgRect)
            if r.contains(point) {
                return (item.id, normRect)
            }
        }
        return nil
    }

    // MARK: - Mouse & Scroll Events

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let imgRect = imageRect
        let target = hitSmartTarget(at: pt, in: imgRect)
        if target?.id != hoveredTarget?.id {
            hoveredTarget = target
            needsDisplay = true
        }
        updateCursor(for: pt, in: imgRect)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredTarget != nil {
            hoveredTarget = nil
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    private func updateCursor(for point: CGPoint, in imgRect: CGRect) {
        guard let vm = viewModel else { return }
        if hitSelectedHandle(at: point, in: imgRect) != nil {
            NSCursor.crosshair.set()
            return
        }
        switch vm.tool {
        case .smart:
            if hoveredTarget != nil {
                NSCursor.pointingHand.set()
            } else if imgRect.contains(point) {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        case .rectangle:
            if hitExistingRectItem(at: point, in: imgRect) != nil {
                NSCursor.openHand.set()
            } else if imgRect.contains(point) {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        case .brush:
            if imgRect.contains(point) {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let vm = viewModel else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let imgRect = imageRect
        guard imgRect.width > 0, imgRect.height > 0 else { return }

        if vm.tool == .brush {
            guard imgRect.contains(pt) else { return }
            let norm = normalizedPoint(for: pt, in: imgRect)
            strokePoints = [norm]
            dragMode = .brushStroke
            needsDisplay = true
            return
        }

        // Priority 1: Resize handle on currently selected rect
        if let (id, handle, initialRect) = hitSelectedHandle(at: pt, in: imgRect) {
            dragMode = .resizeRect(itemID: id, handle: handle, initialRect: initialRect, baseDoc: vm.document)
            return
        }

        // Priority 2 (rectangle tool): Select & move existing rect
        if vm.tool == .rectangle, let (id, initialRect) = hitExistingRectItem(at: pt, in: imgRect) {
            vm.selectItem(id)
            dragMode = .moveRect(itemID: id, startPoint: pt, initialRect: initialRect, baseDoc: vm.document)
            NSCursor.closedHand.set()
            return
        }

        // Priority 2 (smart tool): Moving already-selected rect if dragging inside it
        if vm.tool == .smart,
           let selectedID = vm.selectedItemID,
           let item = vm.document.item(id: selectedID),
           case let .rect(initialRect) = item.geometry,
           viewRect(for: initialRect, in: imgRect).contains(pt),
           hitSmartTarget(at: pt, in: imgRect) == nil {
            dragMode = .moveRect(itemID: selectedID, startPoint: pt, initialRect: initialRect, baseDoc: vm.document)
            NSCursor.closedHand.set()
            return
        }

        // Otherwise start potential manual rect creation (or click-to-toggle on mouseUp)
        dragMode = .createRect(start: pt, current: pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let vm = viewModel else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let imgRect = imageRect
        guard imgRect.width > 0, imgRect.height > 0 else { return }

        switch dragMode {
        case let .createRect(start, _):
            dragMode = .createRect(start: start, current: pt)
            needsDisplay = true

        case let .moveRect(itemID, startPoint, initialRect, baseDoc):
            let dx = Double((pt.x - startPoint.x) / imgRect.width)
            let dy = Double((startPoint.y - pt.y) / imgRect.height)
            let newX = min(max(0, initialRect.x + dx), max(0, 1 - initialRect.width))
            let newY = min(max(0, initialRect.y + dy), max(0, 1 - initialRect.height))
            let moved = LumaCore.NormalizedRect(
                x: newX,
                y: newY,
                width: initialRect.width,
                height: initialRect.height
            )
            vm.updateRectGeometry(id: itemID, to: moved, baseDocument: baseDoc)
            needsDisplay = true

        case let .resizeRect(itemID, handle, initialRect, baseDoc):
            let cursorNorm = normalizedPoint(for: pt, in: imgRect)
            let minSpan = 0.01
            var left = initialRect.minX
            var right = initialRect.maxX
            var top = initialRect.minY
            var bottom = initialRect.maxY

            switch handle {
            case .topLeft:
                left = min(cursorNorm.x, right - minSpan)
                top = min(cursorNorm.y, bottom - minSpan)
            case .topRight:
                right = max(cursorNorm.x, left + minSpan)
                top = min(cursorNorm.y, bottom - minSpan)
            case .bottomLeft:
                left = min(cursorNorm.x, right - minSpan)
                bottom = max(cursorNorm.y, top + minSpan)
            case .bottomRight:
                right = max(cursorNorm.x, left + minSpan)
                bottom = max(cursorNorm.y, top + minSpan)
            }
            let resized = LumaCore.NormalizedRect(
                x: left,
                y: top,
                width: right - left,
                height: bottom - top
            )
            vm.updateRectGeometry(id: itemID, to: resized, baseDocument: baseDoc)
            needsDisplay = true

        case .brushStroke:
            let clamped = CGPoint(
                x: min(max(imgRect.minX, pt.x), imgRect.maxX),
                y: min(max(imgRect.minY, pt.y), imgRect.maxY)
            )
            if let last = strokePoints.last {
                let lastView = viewPoint(for: last, in: imgRect)
                guard hypot(clamped.x - lastView.x, clamped.y - lastView.y) >= 2.0 else { return }
            }
            strokePoints.append(normalizedPoint(for: clamped, in: imgRect))
            needsDisplay = true

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let vm = viewModel else {
            dragMode = .none
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let imgRect = imageRect
        let mode = dragMode
        dragMode = .none

        switch mode {
        case let .createRect(start, _):
            let dragDist = hypot(pt.x - start.x, pt.y - start.y)
            if dragDist <= 4 {
                // Click behavior
                if vm.tool == .smart, let target = hitSmartTarget(at: pt, in: imgRect) {
                    vm.toggleSmartTarget(target)
                } else if let (id, _) = hitExistingRectItem(at: pt, in: imgRect) {
                    vm.selectItem(id)
                } else {
                    vm.selectItem(nil)
                }
            } else {
                let rawRect = CGRect(
                    x: min(start.x, pt.x),
                    y: min(start.y, pt.y),
                    width: abs(pt.x - start.x),
                    height: abs(pt.y - start.y)
                )
                let norm = normalizedRect(from: rawRect, in: imgRect)
                if norm.width > 0.003 && norm.height > 0.003 {
                    vm.addManualRect(norm)
                }
            }

        case .brushStroke:
            vm.addBrushStroke(strokePoints)
            strokePoints = []

        case .moveRect, .resizeRect:
            updateCursor(for: pt, in: imgRect)

        case .none:
            break
        }
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        guard let vm = viewModel, event.magnification != 0 else { return }
        let updated = vm.zoomScale * max(0.5, 1 + event.magnification)
        vm.zoomScale = min(4.0, max(0.25, updated))
        if vm.zoomScale <= 1.0 {
            panOffset = .zero
        }
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard let vm = viewModel else { return }
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY
            guard delta != 0 else { return }
            let factor: CGFloat = delta > 0 ? 1.06 : 0.94
            vm.zoomScale = min(4.0, max(0.25, vm.zoomScale * factor))
            if vm.zoomScale <= 1.0 {
                panOffset = .zero
            }
            needsDisplay = true
            return
        }
        if vm.zoomScale > 1.0 {
            panOffset.x += event.scrollingDeltaX
            panOffset.y -= event.scrollingDeltaY
            let limitX = max(0, (imageRect.width - bounds.width) / 2 + 40)
            let limitY = max(0, (imageRect.height - bounds.height) / 2 + 40)
            panOffset.x = min(limitX, max(-limitX, panOffset.x))
            panOffset.y = min(limitY, max(-limitY, panOffset.y))
            needsDisplay = true
        }
    }
}

// MARK: - Display Helpers

private extension SensitiveCategory {
    var displayName: String {
        switch self {
        case .phone: return L10n.text("手机号")
        case .email: return L10n.text("邮箱")
        case .identityCard: return L10n.text("身份证")
        case .bankCard: return L10n.text("银行卡")
        case .ipAddress: return L10n.text("IP 地址")
        case .apiKeyToken: return "API Key"
        case .passwordValue: return L10n.text("密码/密钥")
        case .urlSensitiveParameter: return L10n.text("URL 敏感参数")
        }
    }
}
