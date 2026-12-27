import AppKit
import SwiftUI
import ImageIO
import LumaCore

// Serialize decodes during bursts of captures. The original stays on disk for all actions.
actor ResultPreviewLoader {
    static let bounds = CGSize(width: 560, height: 330)

    func load(_ url: URL, backingScale: CGFloat) -> CGImage? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? CGFloat, width > 0,
              let height = info[kCGImagePropertyPixelHeight] as? CGFloat, height > 0 else { return nil }
        let bounds = Self.bounds
        let scale = min(1, backingScale * min(bounds.width / width, bounds.height / height))
        // At modest reductions the PNG thumbnail decoder retained large scratch
        // buffers across repeated 4K captures. Draw once into a display-sized bitmap.
        // Keep ImageIO downsampling for long images so they never need a full redraw.
        if scale > 0.25, scale < 1, width * height <= 4096 * 2304,
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
           let space = image.colorSpace, space.model == .rgb,
           let context = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                                   bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            return context.makeImage()
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(ceil(max(width, height) * scale)))
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

@MainActor
final class CaptureResultToolbarController: NSObject {
    private let pinWindowManager: PinWindowManager
    private let resultActions: ResultActions
    private let onBlurAsset: ((CaptureAsset) -> Void)?
    private let viewModel = CaptureResultPreviewViewModel()
    private let loader = ResultPreviewLoader()
    private(set) var loadTask: Task<Void, Never>?
    private(set) var exportTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    var previewImage: NSImage? { viewModel.previewImage }
    private var panel: NSPanel?
    var toolbarAnchor: NSView? { viewModel.toolbarAnchor ?? panel?.contentView }
    var onTourAction: ((LumaShortcut) -> Void)?
    var previewWindow: NSWindow? { panel?.isVisible == true ? panel : nil }
    private var asset: CaptureAsset?
    var activeAssetID: UUID? { panel?.isVisible == true ? asset?.id : nil }

    init(pinWindowManager: PinWindowManager, resultActions: ResultActions, onBlur: ((CaptureAsset) -> Void)? = nil) {
        self.pinWindowManager = pinWindowManager
        self.resultActions = resultActions
        self.onBlurAsset = onBlur
        super.init()

        viewModel.onPin = { [weak self] in self?.pin() }
        viewModel.onCopy = { [weak self] in self?.export(.copy) }
        viewModel.onSave = { [weak self] in self?.export(.save) }
        viewModel.onOCR = { [weak self] in self?.ocr() }
        viewModel.onTranslate = { [weak self] in self?.translate() }
        viewModel.onBlur = { [weak self] in self?.blur() }
        viewModel.onClose = { [weak self] in self?.close() }
    }

    func show(asset: CaptureAsset, onboarding: Bool = false) {
        guard let url = asset.fileURL else {
            resultActions.showError(title: L10n.text("无法显示截图"), message: L10n.text("截图不存在或无法读取。"))
            return
        }
        releaseTask?.cancel()
        releaseTask = nil
        cancelExport()
        self.asset = asset
        viewModel.modeTitle = asset.previewTitle
        viewModel.dimensionText = "\(asset.pixelWidth) × \(asset.pixelHeight)"

        loadTask?.cancel()
        viewModel.isLoading = true
        viewModel.previewImage = nil
        let cardSize = computeCardSize(for: asset)
        let panel = makePanelIfNeeded(initialSize: cardSize)
        panel.level = .floating

        let targetFrame = anchoredPanelFrame(size: cardSize)
        panel.setFrame(targetFrame, display: true)
        panel.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()
        let backingScale = panel.backingScaleFactor
        loadTask = Task { [weak self, loader] in
            let image = await loader.load(url, backingScale: backingScale)
            guard !Task.isCancelled, let self else { return }
            guard let image else {
                dismissPanel()
                resultActions.showError(title: L10n.text("无法显示截图"), message: L10n.text("截图不存在或无法读取。"))
                return
            }
            viewModel.previewImage = NSImage(cgImage: image, size: .zero)
            viewModel.isLoading = false
        }
        if onboarding {
            viewModel.guide.markShown()
        } else {
            viewModel.guide.showOnce()
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func export(_ action: ResultActions.ExportAction) {
        guard let asset, exportTask == nil else { return }
        if action == .save { panel?.level = .normal }
        exportTask = Task { [weak self, resultActions] in
            let success = await resultActions.exportImage(asset, document: .init(), action: action)
            guard !Task.isCancelled, let self, self.asset?.id == asset.id else { return }
            exportTask = nil
            panel?.level = .floating
            guard success else { return }
            dismissPanel()
            onTourAction?(action == .copy ? .copy : .save)
        }
    }

    private func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
    }

    private func pin() {
        guard let asset else { return }
        close()
        pinWindowManager.show(asset: asset)
    }

    private func ocr() {
        guard let asset else { return }
        dismissPanel()
        onTourAction?(.ocr)
        resultActions.recognizeText(asset: asset)
    }

    private func translate() {
        guard let asset else { return }
        dismissPanel()
        onTourAction?(.translate)
        resultActions.translateImage(asset: asset)
    }

    private func blur() {
        guard let asset else { return }
        close()
        onBlurAsset?(asset)
    }

    private func close() {
        onTourAction?(.close)
        dismissPanel()
    }

    private func dismissPanel() {
        cancelExport()
        viewModel.guide.dismiss()
        panel?.orderOut(nil)
        loadTask?.cancel()
        loadTask = nil
        viewModel.isLoading = false
        viewModel.previewImage = nil
        asset = nil
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, asset == nil else { return }
            panel = nil
        }
    }

    // MARK: - Panel Construction & Layout

    private func computeCardSize(for asset: CaptureAsset) -> CGSize {
        let horizontalPadding: CGFloat = 24
        let headerAndToolbarHeight: CGFloat = 94

        let logicalWidth: CGFloat
        let logicalHeight: CGFloat
        if asset.pixelWidth > 0, asset.pixelHeight > 0 {
            let scale = max(1, CGFloat(asset.scale))
            logicalWidth = CGFloat(asset.pixelWidth) / scale
            logicalHeight = CGFloat(asset.pixelHeight) / scale
        } else {
            logicalWidth = 420
            logicalHeight = 240
        }

        let maxPreviewWidth = ResultPreviewLoader.bounds.width
        let maxPreviewHeight = ResultPreviewLoader.bounds.height
        let minPreviewWidth: CGFloat = 496
        let minPreviewHeight: CGFloat = 140

        let fitScale = min(1.0, min(maxPreviewWidth / max(1, logicalWidth), maxPreviewHeight / max(1, logicalHeight)))
        let fittedWidth = logicalWidth * fitScale
        let fittedHeight = logicalHeight * fitScale

        let previewWidth = min(maxPreviewWidth, max(minPreviewWidth, fittedWidth))
        let previewHeight = min(maxPreviewHeight, max(minPreviewHeight, fittedHeight))

        return CGSize(
            width: (previewWidth + horizontalPadding).rounded(),
            height: (previewHeight + headerAndToolbarHeight).rounded()
        )
    }

    private func anchoredPanelFrame(size: CGSize) -> CGRect {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 26
        let x = max(visibleFrame.minX + margin, visibleFrame.maxX - size.width - margin)
        let y = visibleFrame.minY + margin
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func makePanelIfNeeded(initialSize: CGSize) -> NSPanel {
        if let panel { return panel }

        let rect = CGRect(origin: .zero, size: initialSize)
        let hostingView = ResultFirstMouseHostingView(rootView: CaptureResultPreviewView(viewModel: viewModel))
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = rect

        let panel = KeyableResultPanel(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.actionHandler = { [weak self] shortcut in
            guard let self else { return }
            switch shortcut {
            case .copy: self.export(.copy)
            case .pin: self.pin()
            case .save: self.export(.save)
            case .ocr: self.ocr()
            case .translate: self.translate()
            case .blur: self.blur()
            case .close: self.close()
            }
        }
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if #available(macOS 26.0, *) {
            let glassView = ResultFirstMouseGlassEffectView(frame: rect)
            glassView.style = .regular
            glassView.cornerRadius = 20
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = hostingView
            panel.contentView = glassView
        } else {
            panel.contentView = hostingView
        }

        panel.setContentSize(initialSize)
        self.panel = panel
        return panel
    }
}

// MARK: - Window Subclasses

private final class KeyableResultPanel: NSPanel {
    var actionHandler: ((LumaShortcut) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let shortcut = shortcut(for: event) {
            actionHandler?(shortcut)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let shortcut = shortcut(for: event) {
            actionHandler?(shortcut)
        } else {
            super.keyDown(with: event)
        }
    }

    private func shortcut(for event: NSEvent) -> LumaShortcut? {
        let flags = event.modifierFlags
        return LumaShortcutMatcher.match(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            command: flags.contains(.command),
            option: flags.contains(.option),
            control: flags.contains(.control),
            shift: flags.contains(.shift)
        )
    }
}

private final class ResultFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@available(macOS 26.0, *)
private final class ResultFirstMouseGlassEffectView: NSGlassEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - ViewModel

@MainActor
private final class CaptureResultPreviewViewModel: ObservableObject {
    let guide = FeatureGuide(.preview)
    weak var toolbarAnchor: NSView?
    @Published var isLoading = false
    @Published var previewImage: NSImage?
    @Published var modeTitle: String = L10n.text("区域截图")
    @Published var dimensionText: String = ""

    var onPin: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onBlur: (() -> Void)?
    var onClose: (() -> Void)?
}

// MARK: - Legacy Material Fallback (< macOS 26)

private struct ResultLegacyMaterialBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .hudWindow
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}

// MARK: - SwiftUI Liquid Glass Result View

private struct CaptureResultPreviewView: View {
    @ObservedObject var viewModel: CaptureResultPreviewViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var closeHovered = false

    var body: some View {
        ZStack {
            if #unavailable(macOS 26.0) {
                ResultLegacyMaterialBackground()
            }

            VStack(spacing: 10) {
                headerRow
                    .zIndex(1)
                imagePreviewStage
                actionToolbar
                    .background(SpotlightAnchor { viewModel.toolbarAnchor = $0 })
                    .guideTarget(.actions, in: viewModel.guide)
                    .zIndex(2)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .modifier(ResultLegacyChromeModifier(colorScheme: colorScheme))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text(viewModel.modeTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))

            if !viewModel.dimensionText.isEmpty {
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)

                Text(viewModel.dimensionText)
                    .font(.system(size: 11.5, weight: .regular, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            FeatureGuideButton(guide: viewModel.guide)
            Button {
                viewModel.onClose?()
            } label: {
                SVGIconView(icon: .close, size: 11, lineWidth: 1.9)
                    .foregroundStyle(closeHovered ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(closeHovered ? 0.10 : 0.0))
                    )
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: closeHovered)
            .overlay(alignment: .trailing) {
                if closeHovered {
                    HoverShortcutTooltip(title: L10n.text("关闭"), shortcut: "Esc")
                        .offset(x: -30)
                        .transition(.opacity.combined(with: .offset(x: 4)))
                }
            }
            .help(L10n.text("关闭 (Esc)"))
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    private var imagePreviewStage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark ? Color.black.opacity(0.20) : Color.black.opacity(0.035))

            if let image = viewModel.previewImage {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(4)
            } else if viewModel.isLoading {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("正在加载截图预览"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                    lineWidth: 0.5
                )
        )
    }

    private var actionToolbar: some View {
        HStack(spacing: 4) {
            ToolbarSVGActionButton(
                icon: .blur,
                title: L10n.text("模糊"),
                tooltipTitle: L10n.text("智能模糊"),
                shortcutHint: "⌘B",
                tooltipAlignment: .topLeading,
                statusTint: nil
            ) { viewModel.onBlur?() }

            ToolbarSVGActionButton(
                icon: .pin,
                title: L10n.text("贴图"),
                tooltipTitle: L10n.text("贴图"),
                shortcutHint: "⌘P",
                tooltipAlignment: .topLeading,
                statusTint: nil
            ) {
                viewModel.onPin?()
            }

            ToolbarSVGActionButton(
                icon: .copy,
                title: L10n.text("复制"),
                tooltipTitle: L10n.text("复制"),
                shortcutHint: "⌘C",
                tooltipAlignment: .top,
                statusTint: nil
            ) {
                viewModel.onCopy?()
            }

            ToolbarSVGActionButton(
                icon: .save,
                title: L10n.text("保存"),
                tooltipTitle: L10n.text("保存位置"),
                shortcutHint: "⌘S",
                tooltipAlignment: .top,
                statusTint: nil
            ) {
                viewModel.onSave?()
            }

            ToolbarSVGActionButton(
                icon: .ocr,
                title: L10n.text("提取文字"),
                tooltipTitle: L10n.text("提取文字"),
                shortcutHint: "⌘O",
                tooltipAlignment: .top,
                statusTint: nil
            ) {
                viewModel.onOCR?()
            }
            .guideTarget(.source, in: viewModel.guide)

            ToolbarSVGActionButton(
                icon: .translate,
                title: L10n.text("翻译"),
                tooltipTitle: L10n.text("翻译"),
                shortcutHint: "⌘T",
                tooltipAlignment: .topTrailing,
                statusTint: nil
            ) {
                viewModel.onTranslate?()
            }
        }
        .frame(height: 36)
    }
}

/// Restrained, borderless SVG action button that rests directly on the outer Liquid Glass sheet
/// without double-glass borders; softly highlights on hover or transient success confirmation.
private struct ToolbarSVGActionButton: View {
    let icon: ToolbarSVGIcon
    let title: String
    let tooltipTitle: String
    let shortcutHint: String
    let tooltipAlignment: Alignment
    let statusTint: Color?
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var hoverFillColor: Color {
        if let statusTint {
            return statusTint.opacity(colorScheme == .dark ? 0.18 : 0.12)
        }
        if isHovered {
            return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.075)
        }
        return Color.clear
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SVGIconView(icon: icon, size: 15, lineWidth: 1.7)
                    .foregroundStyle(statusTint ?? Color.primary.opacity(isHovered ? 1.0 : 0.86))

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(statusTint ?? Color.primary.opacity(isHovered ? 1.0 : 0.82))
                    .fixedSize(horizontal: true, vertical: false)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hoverFillColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .overlay(alignment: tooltipAlignment) {
            if isHovered {
                HoverShortcutTooltip(title: tooltipTitle, shortcut: shortcutHint)
                    .offset(y: -30)
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
        }
        .zIndex(isHovered ? 10 : 0)
        .help("\(tooltipTitle) (\(shortcutHint))")
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.easeOut(duration: 0.15), value: statusTint != nil)
    }
}

private struct HoverShortcutTooltip: View {
    let title: String
    let shortcut: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.9))

            Text(shortcut)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colorScheme == .dark ? Color(white: 0.14).opacity(0.94) : Color.white.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                    lineWidth: 0.5
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 6, y: 2)
        .fixedSize()
        .allowsHitTesting(false)
    }
}

private struct ResultLegacyChromeModifier: ViewModifier {
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.82),
                            lineWidth: 1
                        )
                )
        }
    }
}

extension CaptureMode {
    var displayName: String {
        switch self {
        case .region: return L10n.text("区域截图")
        case .display: return L10n.text("全屏截图")
        case .window: return L10n.text("窗口截图")
        case .longCapture: return L10n.text("长截图")
        }
    }
}
