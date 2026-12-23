import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import ClipForgeCore

enum BlurEditorTool: String, CaseIterable, Identifiable {
    case smart
    case rectangle
    case brush

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return "智能"
        case .rectangle: return "矩形"
        case .brush: return "画笔"
        }
    }

    var systemImage: String {
        switch self {
        case .smart: return "sparkles"
        case .rectangle: return "rectangle.dashed"
        case .brush: return "paintbrush.pointed"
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
        case .pixelate: return "马赛克"
        case .gaussianBlur: return "高斯模糊"
        case .crystallize: return "毛玻璃"
        case .solid: return "纯色"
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
    let bounds: ClipForgeCore.NormalizedRect
    let source: RedactionSource
    let label: String
    let priority: Int
}

@MainActor
final class BlurEditorWindowController: NSObject, NSWindowDelegate {
    private let assetStore: AssetStore
    private let resultActions: ResultActions
    private let onPinAsset: ((CaptureAsset) -> Void)?
    private let onCompleted: ((CaptureAsset) -> Void)?
    private let viewModel = BlurEditorViewModel()

    private var panel: BlurEditorPanel?
    private var asset: CaptureAsset?
    private var detectionTask: Task<Void, Never>?
    private var copyFeedbackTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?

    var activeAssetID: UUID? { panel?.isVisible == true ? asset?.id : nil }

    init(
        assetStore: AssetStore,
        resultActions: ResultActions,
        onPinAsset: ((CaptureAsset) -> Void)? = nil,
        onCompleted: ((CaptureAsset) -> Void)? = nil
    ) {
        self.assetStore = assetStore
        self.resultActions = resultActions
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

        guard let url = asset.fileURL,
               let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            showError(title: "无法编辑截图", message: "截图不存在或无法读取。")
            return
        }

        let logicalSize = PinWindowSizing.logicalImageSize(
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            scale: asset.scale,
            fallback: CGSize(width: cgImage.width, height: cgImage.height)
        )

        viewModel.load(
            asset: asset,
            fullCGImage: cgImage,
            logicalSize: logicalSize
        )

        let windowSize = fittedWindowSize(logicalImageSize: logicalSize)
        let panel = makePanelIfNeeded(initialSize: windowSize)
        panel.setFrame(centeredFrame(size: windowSize), display: true)
        syncTrafficLightAlignment(for: panel)
        panel.alphaValue = 0

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        let capturedCG = cgImage
        viewModel.isDetecting = true
        detectionTask = Task { @MainActor [weak self] in
            do {
                let result = try await SmartRedactionDetector().detect(image: capturedCG)
                guard !Task.isCancelled, let self else { return }
                self.viewModel.applyDetectionResult(result)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.viewModel.isDetecting = false
                self.viewModel.detectionError = error.localizedDescription
            }
        }
    }

    func close() {
        detectionTask?.cancel()
        copyFeedbackTask?.cancel()
        exportTask?.cancel()
        panel?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        detectionTask?.cancel()
        copyFeedbackTask?.cancel()
        exportTask?.cancel()
    }

    // MARK: - Actions

    private enum ExportAction { case copy, save, pin, done }

    private func export(_ action: ExportAction) {
        guard let asset, !viewModel.isExporting else { return }
        guard viewModel.renderedPreviewImage != nil else {
            showError(title: "无法导出", message: "遮蔽预览失败，请撤销或调整遮蔽后重试。")
            return
        }
        viewModel.isExporting = true
        let document = viewModel.document
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { viewModel.isExporting = false }
            do {
                try await RedactionRenderer.withExportedAsset(asset, document: document) { rendered in
                    switch action {
                    case .copy:
                        if self.resultActions.copyImage(asset: rendered) { self.showCopyFeedback() }
                    case .save:
                        self.resultActions.saveImage(asset: rendered)
                    case .pin, .done:
                        let result = document.items.isEmpty ? asset : try await self.assetStore.register(rendered)
                        try Task.checkCancellation()
                        self.close()
                        if action == .pin { self.onPinAsset?(result) } else { self.onCompleted?(result) }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { showError(title: "导出失败", message: error.localizedDescription) }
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
        panel.title = "智能模糊"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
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

        // Let the canvas span edge-to-edge on the native window surface so the floating
        // macOS 26 Liquid Glass toolbars refract the canvas cleanly without glass-on-glass.
        panel.contentView = hostingView
        syncTrafficLightAlignment(for: panel)

        self.panel = panel
        return panel
    }

    private func syncTrafficLightAlignment(for panel: NSPanel) {
        panel.layoutIfNeeded()
        if let zoomButton = panel.standardWindowButton(.zoomButton) {
            let rectInWindow = zoomButton.convert(zoomButton.bounds, to: nil)
            let centerFromTop = panel.frame.height - rectInWindow.midY
            let trailingX = rectInWindow.maxX
            if centerFromTop > 6 && centerFromTop < 48 {
                viewModel.trafficLightCenterY = centerFromTop
            }
            if trailingX > 40 && trailingX < 120 {
                viewModel.trafficLightTrailingX = trailingX
            }
        }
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
    @Published var originalPreviewImage: NSImage?
    @Published var renderedPreviewImage: NSImage?
    @Published var dimensionText: String = ""
    @Published var justCopied: Bool = false
    @Published var trafficLightCenterY: CGFloat = 15
    @Published var trafficLightTrailingX: CGFloat = 68

    private var previewBaseCG: CGImage?
    private var logicalImageSize: CGSize = .zero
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

    func load(asset: CaptureAsset, fullCGImage: CGImage, logicalSize: CGSize) {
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
        dimensionText = "\(asset.pixelWidth) × \(asset.pixelHeight)"

        let base = RedactionRenderer.shared.makePreviewBaseImage(from: fullCGImage, maxEdge: 1800)
        previewBaseCG = base
        logicalImageSize = logicalSize

        let originalNS = NSImage(cgImage: base, size: logicalSize)
        originalPreviewImage = originalNS
        renderedPreviewImage = originalNS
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
                label: "二维码",
                priority: 30
            ))
        }
        for rect in result.faces {
            built.append(SmartRedactionTarget(
                id: UUID(),
                bounds: rect,
                source: .smartFace,
                label: "人脸",
                priority: 25
            ))
        }
        for line in result.textLines {
            built.append(SmartRedactionTarget(
                id: line.id,
                bounds: line.bounds,
                source: .smartTextLine,
                label: "文字",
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

    func addManualRect(_ rect: ClipForgeCore.NormalizedRect) {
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
        to rect: ClipForgeCore.NormalizedRect,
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
        refreshPreview()
    }

    private func refreshPreview() {
        guard let base = previewBaseCG else { return }
        if document.items.isEmpty {
            renderedPreviewImage = originalPreviewImage
            return
        }
        renderedPreviewImage = RedactionRenderer.shared.renderPreview(
            baseImage: base,
            items: document.items,
            logicalSize: logicalImageSize
        )
    }
}

// MARK: - SwiftUI Native macOS 26 Liquid Glass Root View

private struct BlurEditorRootView: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var topGlassNamespace
    @Namespace private var smartGlassNamespace
    @Namespace private var bottomGlassNamespace
    @Namespace private var swatchNamespace

    var body: some View {
        ZStack {
            // Full-bleed interactive canvas so floating Liquid Glass chrome refracts the image
            canvasStage
                .ignoresSafeArea()

            // Floating Liquid Glass controls + subtle window drag region at top
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    WindowDragHandleView()
                        .frame(height: 44)
                    topFloatingBars
                }

                if viewModel.renderedPreviewImage == nil {
                    Text("遮蔽预览失败，已阻止导出。请撤销后重试。")
                        .padding(8).background(.regularMaterial, in: Capsule())
                } else if viewModel.isComparingOriginal {
                    compareOriginalPill
                        .padding(.top, 10)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                Spacer(minLength: 0)

                bottomFloatingDock
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: viewModel.tool)
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: viewModel.styleKind)
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: viewModel.isDetecting)
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: viewModel.isComparingOriginal)
            .animation(.snappy(duration: 0.22), value: viewModel.justCopied)
        }
        .allowsHitTesting(!viewModel.isExporting)
        .overlay {
            if viewModel.isExporting {
                ProgressView("正在导出…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var topFloatingBars: some View {
        let headerRowHeight: CGFloat = 32
        let topPadding: CGFloat = max(6, viewModel.trafficLightCenterY - headerRowHeight / 2)
        let titleVerticalOffset = viewModel.trafficLightCenterY - (topPadding + headerRowHeight / 2)

        return VStack(spacing: 8) {
            // Row 1: Title, drawing tools, style and parameters
            HStack(spacing: 10) {
                // Clean native title & dimensions aligned pixel-level with the three traffic lights
                HStack(spacing: 6) {
                    Text("智能模糊")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if !viewModel.dimensionText.isEmpty {
                        Text(viewModel.dimensionText)
                            .font(.system(size: 11.5, weight: .regular, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, max(62, viewModel.trafficLightTrailingX + 10 - 14))
                .offset(y: titleVerticalOffset)
                .allowsHitTesting(false)

                Spacer(minLength: 4)

                BlurEditorControls(tool: $viewModel.tool, style: Binding(
                    get: { viewModel.styleKind },
                    set: { viewModel.selectStyleKind($0) }
                ))

                LiquidGlassContainerBox(spacing: 8) {
                    HStack(spacing: 8) {
                        // Morphing Parameter Capsule: Intensity Slider <-> Solid Color Swatches
                        Group {
                            if viewModel.styleKind == .solid {
                                solidSwatchPicker
                            } else {
                                HStack(spacing: 7) {
                                    Image(systemName: "aqi.medium")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Slider(
                                        value: Binding(
                                            get: { viewModel.intensity },
                                            set: { viewModel.updateIntensity($0) }
                                        ),
                                        in: 0.05...1.0,
                                        onEditingChanged: { viewModel.handleIntensityEditingChanged($0) }
                                    )
                                    .controlSize(.small)
                                    .frame(width: 96)
                                }
                                .padding(.horizontal, 11)
                                .frame(height: 30)
                            }
                        }
                        .modifier(LiquidGlassSurfaceModifier(
                            tint: nil,
                            interactive: true,
                            glassID: "paramControl",
                            namespace: topGlassNamespace
                        ))

                        // Brush width capsule materializes smoothly when Brush tool is active
                        if viewModel.tool == .brush {
                            HStack(spacing: 6) {
                                Image(systemName: "scribble.variable")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Slider(
                                    value: Binding(
                                        get: { viewModel.brushWidth },
                                        set: { viewModel.updateBrushWidth($0) }
                                    ),
                                    in: 0.008...0.08
                                )
                                .controlSize(.small)
                                .frame(width: 72)
                            }
                            .padding(.horizontal, 11)
                            .frame(height: 30)
                            .modifier(LiquidGlassSurfaceModifier(
                                tint: nil,
                                interactive: true,
                                glassID: "brushWidthControl",
                                namespace: topGlassNamespace,
                                materialize: true
                            ))
                        }
                    }
                }
            }
            .frame(height: headerRowHeight)

            // Row 2: Unified Smart Recognition Glass Toggle + Subtle Hint
            LiquidGlassContainerBox(spacing: 8) {
                HStack(spacing: 8) {
                    if viewModel.isDetecting {
                        HStack(spacing: 7) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .symbolEffect(.pulse)
                            Text("正在智能识别…")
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
                        Label("智能识别失败，请手动遮蔽", systemImage: "exclamationmark.triangle")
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
                                Text("智能识别")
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
                        .help("显示或隐藏智能识别框（单击识别框直接遮蔽或取消）")
                    }

                    Spacer(minLength: 8)

                    Text(hintText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .modifier(LiquidGlassSurfaceModifier(
                            tint: nil,
                            interactive: false,
                            glassID: "hintPill",
                            namespace: smartGlassNamespace
                        ))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, topPadding)
    }

    private var solidSwatchPicker: some View {
        HStack(spacing: 5) {
            ForEach(SolidRedactionFill.allCases, id: \.self) { fill in
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        viewModel.selectSolidFill(fill)
                    }
                } label: {
                    ZStack {
                        swatchVisual(for: fill)
                            .frame(width: 18, height: 18)
                            .clipShape(Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.6)
                            )

                        if viewModel.solidFill == fill {
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                                .frame(width: 23, height: 23)
                                .matchedGeometryEffect(id: "activeSwatch", in: swatchNamespace)
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(fill.displayName)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
    }

    @ViewBuilder
    private func swatchVisual(for fill: SolidRedactionFill) -> some View {
        switch fill {
        case .black:
            Color(white: 0.10)
        case .white:
            Color.white
        case .gray:
            Color(white: 0.72)
        case .autoBackground:
            ZStack {
                LinearGradient(
                    colors: [.blue.opacity(0.75), .purple.opacity(0.75), .orange.opacity(0.75)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "eyedropper")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    private var compareOriginalPill: some View {
        Label("原图对比 · 松开恢复", systemImage: "eye.fill")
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

    private var hintText: String {
        switch viewModel.tool {
        case .smart:
            return "单击文字/敏感项打码 · 空白拖拽画框 · 空格看原图"
        case .rectangle:
            return "拖拽框选 · 点选可移动/缩放 · ⌘Z 撤销"
        case .brush:
            return "按住涂抹任意区域 · ⌘Z 撤销"
        }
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
                        tooltip: "撤销 (⌘Z)",
                        disabled: !viewModel.document.canUndo
                    ) {
                        viewModel.undo()
                    }
                    GlassDockIconButton(
                        icon: "arrow.uturn.forward",
                        tooltip: "重做 (⇧⌘Z)",
                        disabled: !viewModel.document.canRedo
                    ) {
                        viewModel.redo()
                    }
                    GlassDockIconButton(
                        icon: "xmark.bin",
                        tooltip: "清空所有遮蔽",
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

                // Press-and-hold Original Compare Glass Pill
                HStack(spacing: 5) {
                    Image(systemName: viewModel.isComparingOriginal ? "eye.fill" : "eye")
                        .font(.system(size: 12, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    Text("原图")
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
                .help("按住查看无码原图 (空格键)")

                // Zoom Glass Capsule
                HStack(spacing: 2) {
                    GlassDockIconButton(
                        icon: "minus.magnifyingglass",
                        tooltip: "缩小 (⌘-)",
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
                    .help("适应窗口 (⌘0)")
                    GlassDockIconButton(
                        icon: "plus.magnifyingglass",
                        tooltip: "放大 (⌘+)",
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

                Spacer(minLength: 8)

                // Right native Apple Liquid Glass Action Buttons
                HStack(spacing: 7) {
                    Button("取消") {
                        viewModel.onCancel?()
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))

                    Button {
                        viewModel.onPin?()
                    } label: {
                        Label("贴图", systemImage: "pin")
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))
                    .help("直接贴图 (⌘P)")

                    Button {
                        viewModel.onSave?()
                    } label: {
                        Label("保存", systemImage: "square.and.arrow.down")
                    }
                    .modifier(NativeGlassButtonModifier(tint: nil))
                    .help("保存位置 (⌘S)")

                    Button {
                        viewModel.onCopy?()
                    } label: {
                        Label(
                            viewModel.justCopied ? "已复制" : "复制",
                            systemImage: viewModel.justCopied ? "checkmark" : "doc.on.doc"
                        )
                        .contentTransition(.symbolEffect(.replace))
                    }
                    .modifier(NativeGlassButtonModifier(tint: viewModel.justCopied ? .green.opacity(0.62) : nil))
                    .help("复制结果 (⌘C)")

                    Button {
                        viewModel.onDone?()
                    } label: {
                        Label("完成", systemImage: "checkmark")
                            .fontWeight(.semibold)
                    }
                    .modifier(NativeGlassButtonModifier(tint: .accentColor.opacity(0.62)))
                    .help("保存更改并返回预览 (Return)")
                }
                .controlSize(.large)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}

// MARK: - Official Apple Liquid Glass Helpers (macOS 26+ with macOS 14-15 Material Fallback)

struct BlurEditorControls: View {
    @Binding var tool: BlurEditorTool
    @Binding var style: BlurStyleKind

    var body: some View {
        LiquidGlassContainerBox(spacing: 0) {
            HStack(spacing: 10) {
                if #available(macOS 26.0, *) {
                    toolPicker
                        .padding(1)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    styleMenu
                        .menuStyle(.borderlessButton)
                        .frame(width: 110, height: 30)
                        .contentShape(Capsule())
                        .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    toolPicker
                    styleMenu
                        .menuStyle(.button)
                        .modifier(NativeGlassButtonModifier(tint: nil))
                }
            }
        }
        .controlSize(.large)
        .fixedSize()
    }

    private var toolPicker: some View {
        Picker("绘制工具", selection: $tool) {
            ForEach(BlurEditorTool.allCases) { item in
                Label(item.title, systemImage: item.systemImage).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var styleMenu: some View {
        Menu {
            Picker("遮蔽样式", selection: $style) {
                ForEach(BlurStyleKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(style.title).frame(minWidth: 56)
        }
        .menuIndicator(.visible)
        .menuOrder(.fixed)
        .accessibilityLabel("遮蔽样式")
        .accessibilityValue(style.title)
        .help("选择遮蔽样式")
    }
}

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

/// Invisible top drag strip allowing the user to move the window from empty titlebar space
/// without interfering with canvas mouse dragging.
private struct WindowDragHandleView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        WindowDragNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowDragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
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
        case moveRect(itemID: UUID, startPoint: CGPoint, initialRect: ClipForgeCore.NormalizedRect, baseDoc: RedactionDocument)
        case resizeRect(itemID: UUID, handle: CornerHandle, initialRect: ClipForgeCore.NormalizedRect, baseDoc: RedactionDocument)
        case brushStroke(points: [NormalizedPoint])
    }

    private enum CornerHandle: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private var dragMode: DragMode = .none
    private var hoveredTarget: SmartRedactionTarget?
    private var panOffset: CGPoint = .zero
    private var lastZoomScale: CGFloat = 1.0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncFromViewModel() {
        let currentZoom = viewModel?.zoomScale ?? 1.0
        if currentZoom <= 1.0 && lastZoomScale > 1.0 {
            panOffset = .zero
        }
        lastZoomScale = currentZoom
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

    private var displayImage: NSImage? {
        guard let vm = viewModel else { return nil }
        return vm.isComparingOriginal ? vm.originalPreviewImage : vm.renderedPreviewImage
    }

    private var imageRect: CGRect {
        guard let image = displayImage, image.size.width > 0, image.size.height > 0 else {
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

        let fitScale = min(safeRect.width / image.size.width, safeRect.height / image.size.height)
        let zoom = viewModel?.zoomScale ?? 1.0
        let finalW = image.size.width * fitScale * zoom
        let finalH = image.size.height * fitScale * zoom
        return CGRect(
            x: safeRect.midX - finalW / 2 + panOffset.x,
            y: safeRect.midY - finalH / 2 + panOffset.y,
            width: finalW,
            height: finalH
        )
    }

    private func viewRect(for norm: ClipForgeCore.NormalizedRect, in imgRect: CGRect) -> CGRect {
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

    private func normalizedRect(from viewRect: CGRect, in imgRect: CGRect) -> ClipForgeCore.NormalizedRect {
        let clipped = viewRect.intersection(imgRect)
        guard clipped.width > 0, clipped.height > 0, imgRect.width > 0, imgRect.height > 0 else {
            return ClipForgeCore.NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        }
        return ClipForgeCore.NormalizedRect(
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
        guard let vm = viewModel, let image = displayImage else { return }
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
        image.draw(in: imgRect, from: .zero, operation: .sourceOver, fraction: 1.0)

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

        case let .brushStroke(points):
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

            let tagText = "\(isRedacted ? "点击取消" : "点击遮蔽") · \(target.label)"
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

    private func hitSelectedHandle(at point: CGPoint, in imgRect: CGRect) -> (UUID, CornerHandle, ClipForgeCore.NormalizedRect)? {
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

    private func hitExistingRectItem(at point: CGPoint, in imgRect: CGRect) -> (UUID, ClipForgeCore.NormalizedRect)? {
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
            dragMode = .brushStroke(points: [norm])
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
            let moved = ClipForgeCore.NormalizedRect(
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
            let resized = ClipForgeCore.NormalizedRect(
                x: left,
                y: top,
                width: right - left,
                height: bottom - top
            )
            vm.updateRectGeometry(id: itemID, to: resized, baseDocument: baseDoc)
            needsDisplay = true

        case var .brushStroke(points):
            let clamped = CGPoint(
                x: min(max(imgRect.minX, pt.x), imgRect.maxX),
                y: min(max(imgRect.minY, pt.y), imgRect.maxY)
            )
            let norm = normalizedPoint(for: clamped, in: imgRect)
            if let last = points.last {
                let lastView = viewPoint(for: last, in: imgRect)
                if hypot(clamped.x - lastView.x, clamped.y - lastView.y) >= 2.0 {
                    points.append(norm)
                    dragMode = .brushStroke(points: points)
                    needsDisplay = true
                }
            } else {
                points.append(norm)
                dragMode = .brushStroke(points: points)
                needsDisplay = true
            }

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

        case let .brushStroke(points):
            vm.addBrushStroke(points)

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
        case .phone: return "手机号"
        case .email: return "邮箱"
        case .identityCard: return "身份证"
        case .bankCard: return "银行卡"
        case .ipAddress: return "IP 地址"
        case .apiKeyToken: return "API Key"
        case .passwordValue: return "密码/密钥"
        case .urlSensitiveParameter: return "URL 敏感参数"
        }
    }
}

private extension SolidRedactionFill {
    var displayName: String {
        switch self {
        case .black: return "深黑遮蔽"
        case .white: return "纯白遮蔽"
        case .gray: return "浅灰遮蔽"
        case .autoBackground: return "自动吸取背景色"
        }
    }
}
