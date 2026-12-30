import AppKit
import LumaCore
import CoreGraphics
import SwiftUI

enum LongCaptureCompletionAction: Sendable, Equatable {
    case preview
    case copy
    case save
    case pin
    case ocr
    case translate
}

struct LongCaptureOutcome {
    let raster: LongCaptureRaster
    let scale: Double
    let action: LongCaptureCompletionAction
}

@MainActor
final class ManualLongCaptureController: NSObject, NSWindowDelegate {
    private var nextPreview = ContinuousClock.now
    private var scrollOnPreview = false
    private var lastMovement = ContinuousClock.now

    private var borderPanel: NSPanel?
    private var borderView: LongCaptureBorderView?
    private var sidePanel: NSPanel?
    private var viewModel = LongCapturePreviewViewModel()

    private var continuation: CheckedContinuation<LongCaptureOutcome, Error>?
    private var activeTask: Task<Void, Never>?
    private var captureFrame: (@MainActor () async throws -> (image: CGImage, scale: Double))?

    private let processor = LongCaptureProcessor()
    private var canvas: LongCaptureProcessor.Canvas?
    private var consecutiveMismatches = 0
    private var isResetting = false
    private var isCompleting = false

    static func capture(
        globalSelectionRect: CGRect,
        visibleScreenFrame: CGRect,
        captureFrame: @MainActor @escaping () async throws -> (image: CGImage, scale: Double)
    ) async throws -> LongCaptureOutcome {
        let controller = ManualLongCaptureController()
        return try await controller.present(
            globalSelectionRect: globalSelectionRect,
            visibleScreenFrame: visibleScreenFrame,
            captureFrame: captureFrame
        )
    }

    private func present(
        globalSelectionRect: CGRect,
        visibleScreenFrame: CGRect,
        captureFrame: @MainActor @escaping () async throws -> (image: CGImage, scale: Double)
    ) async throws -> LongCaptureOutcome {
        self.captureFrame = captureFrame

        try await initializeCanvas(captureFrame)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LongCaptureOutcome, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.bindViewModelActions()
                self.showBorderOverlay(around: globalSelectionRect)
                self.showSidePreviewPanel(
                    nextTo: globalSelectionRect,
                    visibleFrame: visibleScreenFrame
                )
                self.startPollingLoop()
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelCapture()
            }
        }
    }

    // MARK: - Canvas State

    private func initializeCanvas(
        _ capture: @MainActor () async throws -> (image: CGImage, scale: Double),
        horizontal: Bool = false
    ) async throws {
        try Task.checkCancellation()
        let frame = try await capture()
        let initial = try await processor.begin(image: frame.image, scale: frame.scale, horizontal: horizontal)
        try Task.checkCancellation()
        canvas = initial.canvas
        consecutiveMismatches = 0
        viewModel.scrollEdge = .bottom
        scrollOnPreview = false
        updatePreview(initial)
        setStatus(.capturing)
    }

    private func setStatus(_ state: LongCaptureVisualState, _ message: String? = nil, paused: Bool = false) {
        viewModel.state = state
        viewModel.statusBanner = message
        viewModel.isPaused = paused
        borderView?.state = state
    }

    private func updatePreview(_ update: LongCaptureProcessor.Update) {
        let canvas = update.canvas
        if let image = update.preview {
            showPreview(image)
        }
        viewModel.horizontal = canvas.horizontal
        viewModel.pixelWidth = canvas.width
        viewModel.pixelHeight = canvas.height
        viewModel.lengthMultiplier = canvas.lengthMultiplier
        let range = canvas.viewport
        viewModel.viewportStart = range.start
        viewModel.viewportEnd = range.end
    }

    private func showPreview(_ image: CGImage) {
        nextPreview = .now + .milliseconds(100)
        viewModel.previewImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        if scrollOnPreview {
            viewModel.scrollPulse += 1
            scrollOnPreview = false
        }
    }

    private func flushPausedPreview() {
        guard let canvas, canvas.previewPending else { return }
        activeTask = Task { [weak self, processor] in
            guard let image = try? await processor.preview(canvas), !Task.isCancelled else { return }
            self?.showPreview(image)
        }
    }

    // MARK: - Live Polling Loop

    private func startPollingLoop() {
        activeTask?.cancel()
        lastMovement = .now
        activeTask = Task { @MainActor [weak self] in
            var deadline = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard let self, !Task.isCancelled, self.continuation != nil, !self.viewModel.isPaused else { break }
                let start = ContinuousClock.now
                await self.sampleAndStitchNextFrame()
                if self.viewModel.isPaused { break }
                // One frame in flight. Include capture and matching in the interval.
                let active = start - self.lastMovement < .seconds(1) && self.viewModel.state != .warning
                deadline = start + (active ? .milliseconds(50) : .milliseconds(160))
            }
        }
    }

    private func sampleAndStitchNextFrame() async {
        guard let captureFrame else { return }

        do {
            let captured = try await captureFrame()
            try Task.checkCancellation()
            guard let previous = canvas else { return }
            let update = try await processor.sample(captured.image, previous: previous, previewRequested: .now >= nextPreview)
            // Reset, pause, cancel and finish each cancel the owning task before
            // replacing it. No await is permitted between this check and commit.
            try Task.checkCancellation()
            canvas = update.canvas
            if update.canvas.length > previous.length {
                viewModel.scrollEdge = update.prepended ? .top : .bottom
                scrollOnPreview = true
            }
            if update.motion == .moved || update.preview != nil { updatePreview(update) }
            switch update.motion {
            case .unchanged:
                if consecutiveMismatches > 0 || viewModel.state == .warning {
                    consecutiveMismatches = 0
                    setStatus(.capturing)
                }

            case .noMatch:
                consecutiveMismatches += 1
                if consecutiveMismatches == 2 {
                    setStatus(.warning, L10n.text("画面重复或滚动过快，请回滚到上一位置"))
                }

            case .limitReached:
                flushPausedPreview()
                let limit = previous.maxLength
                let reason = limit < LongCaptureLimits.maxOutputHeight ? L10n.text("内存安全上限") : L10n.text("长度上限")
                setStatus(.warning, L10n.text("下一帧将超出\(reason)（\(limit) px），可保存或复制当前结果"), paused: true)

            case .moved:
                viewModel.guide.dismiss()
                lastMovement = .now
                consecutiveMismatches = 0
                setStatus(.capturing)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, continuation != nil else { return }
            setStatus(.warning, L10n.text("采帧异常：\(error.localizedDescription)"))
        }
    }

    // MARK: - Actions

    private func bindViewModelActions() {
        viewModel.onAction = { [weak self] action in
            self?.complete(with: action)
        }
        viewModel.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        viewModel.onToggleAxis = { [weak self] in
            guard let self, let canvas = self.canvas, canvas.length == canvas.frameLength,
                  !self.isResetting else { return }
            self.resetCapture(toggleAxis: true)
        }
        viewModel.onReset = { [weak self] in
            self?.resetCapture()
        }
        viewModel.onCancel = { [weak self] in
            self?.cancelCapture()
        }
    }

    private func togglePause() {
        guard continuation != nil, !isCompleting, !isResetting else { return }
        if viewModel.isPaused {
            consecutiveMismatches = 0
            setStatus(.capturing)
            startPollingLoop()
        } else {
            activeTask?.cancel()
            setStatus(.paused, L10n.text("已暂停拼接"), paused: true)
            flushPausedPreview()
        }
    }

    private func resetCapture(toggleAxis: Bool = false) {
        guard let captureFrame, continuation != nil, !isCompleting else { return }
        let keepPaused = toggleAxis && viewModel.isPaused
        activeTask?.cancel()
        isResetting = true
        setStatus(.paused, L10n.text("正在重新采集…"), paused: true)
        activeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                if toggleAxis, let canvas = self.canvas {
                    let seed = try await self.processor.seedForAxisChange(canvas)
                    try await self.initializeCanvas({ (seed, canvas.scale) }, horizontal: !canvas.horizontal)
                } else {
                    try await self.initializeCanvas(captureFrame, horizontal: self.viewModel.horizontal)
                }
                guard !Task.isCancelled else { return }
                self.isResetting = false
                if keepPaused {
                    self.setStatus(.paused, L10n.text("已暂停拼接"), paused: true)
                } else {
                    self.startPollingLoop()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isResetting = false
                self.setStatus(.warning, L10n.text("重置失败，已保留原截图。\(error.localizedDescription)"), paused: true)
            }
        }
    }

    private func complete(with action: LongCaptureCompletionAction) {
        guard !isCompleting, !isResetting, continuation != nil, let canvas else { return }
        isCompleting = true
        activeTask?.cancel()
        setStatus(.paused, L10n.text("正在生成长截图…"), paused: true)
        activeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                let raster = try await self.processor.finishForExport(canvas)
                guard !Task.isCancelled, let continuation = self.continuation else { return }
                self.continuation = nil
                self.cleanupWindows()
                continuation.resume(returning: LongCaptureOutcome(raster: raster, scale: canvas.scale, action: action))
            } catch {
                guard !Task.isCancelled, self.continuation != nil else { return }
                self.isCompleting = false
                self.setStatus(.warning, L10n.text("生成失败，可重试或重置。\(error.localizedDescription)"), paused: true)
            }
        }
    }

    private func cancelCapture() {
        activeTask?.cancel()
        guard let continuation else { return }
        self.continuation = nil
        cleanupWindows()
        continuation.resume(throwing: CaptureError.cancelled)
    }

    func windowWillClose(_ notification: Notification) {
        cancelCapture()
    }

    // MARK: - Windows & Placement

    private func showBorderOverlay(around globalSelectionRect: CGRect) {
        let padding: CGFloat = 5
        let overlayFrame = globalSelectionRect.insetBy(dx: -padding, dy: -padding)
        let panel = NSPanel(
            contentRect: overlayFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = LongCaptureBorderView(frame: CGRect(origin: .zero, size: overlayFrame.size), inset: padding)
        panel.contentView = view
        panel.orderFrontRegardless()
        self.borderView = view
        self.borderPanel = panel
    }

    private func showSidePreviewPanel(nextTo globalSelectionRect: CGRect, visibleFrame: CGRect) {
        let gap: CGFloat = 14
        let edgeMargin: CGFloat = 12
        let rightSpace = visibleFrame.maxX - globalSelectionRect.maxX - gap - edgeMargin
        let leftSpace = globalSelectionRect.minX - visibleFrame.minX - gap - edgeMargin

        let preferredWidth: CGFloat = 348
        let minWidth: CGFloat = 248

        let panelWidth: CGFloat
        let x: CGFloat
        if rightSpace >= minWidth {
            panelWidth = min(preferredWidth, rightSpace)
            x = globalSelectionRect.maxX + gap
        } else if leftSpace >= minWidth {
            panelWidth = min(preferredWidth, leftSpace)
            x = globalSelectionRect.minX - gap - panelWidth
        } else {
            panelWidth = min(preferredWidth, max(minWidth, visibleFrame.width - edgeMargin * 2))
            x = visibleFrame.maxX - panelWidth - edgeMargin
        }

        viewModel.compactButtons = panelWidth < 340

        let desiredHeight = min(560, max(380, globalSelectionRect.height))
        let panelSize = CGSize(width: panelWidth.rounded(), height: desiredHeight.rounded())
        let idealY = globalSelectionRect.maxY - panelSize.height
        let clampedY = max(
            visibleFrame.minY + edgeMargin,
            min(visibleFrame.maxY - panelSize.height - edgeMargin, idealY)
        )
        let panelFrame = CGRect(x: x.rounded(), y: clampedY.rounded(), width: panelSize.width, height: panelSize.height)

        let hostingView = LongCaptureFirstMouseHostingView(
            rootView: LongCaptureSidePreviewView(viewModel: viewModel)
        )
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = CGRect(origin: .zero, size: panelSize)

        let panel = LongCaptureFloatingPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.shortcutHandler = { [weak self] shortcut in
            guard let self else { return }
            switch shortcut {
            case .pin: self.complete(with: .pin)
            case .copy: self.complete(with: .copy)
            case .save: self.complete(with: .save)
            case .ocr: self.complete(with: .ocr)
            case .translate: self.complete(with: .translate)
            case .blur: break
            case .close: self.cancelCapture()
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
        panel.delegate = self

        if #available(macOS 26.0, *) {
            let glassView = LongCaptureFirstMouseGlassView(frame: CGRect(origin: .zero, size: panelSize))
            glassView.style = .regular
            glassView.cornerRadius = 20
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = hostingView
            panel.contentView = glassView
        } else {
            panel.contentView = hostingView
        }

        panel.setFrame(panelFrame, display: true)
        panel.orderFrontRegardless()
        self.sidePanel = panel
        panel.layoutIfNeeded()
        viewModel.guide.showOnce()
    }

    private func cleanupWindows() {
        viewModel.guide.dismiss()
        borderPanel?.orderOut(nil)
        borderPanel = nil
        borderView = nil

        sidePanel?.delegate = nil
        sidePanel?.orderOut(nil)
        sidePanel = nil

        activeTask = nil
        captureFrame = nil
        canvas = nil
        viewModel.previewImage = nil
    }
}

// MARK: - Border Overlay View

private enum LongCaptureVisualState: Equatable {
    case capturing
    case warning
    case paused
}

private final class LongCaptureBorderView: NSView {
    private let inset: CGFloat
    var state: LongCaptureVisualState = .capturing {
        didSet {
            if oldValue != state {
                needsDisplay = true
            }
        }
    }

    init(frame: CGRect, inset: CGFloat) {
        self.inset = inset
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let strokeColor: NSColor
        switch state {
        case .capturing:
            strokeColor = NSColor.systemBlue
        case .warning:
            strokeColor = NSColor.systemOrange
        case .paused:
            strokeColor = NSColor.systemGray
        }

        let targetRect = bounds.insetBy(dx: inset - 1.5, dy: inset - 1.5)
        let outerPath = NSBezierPath(roundedRect: targetRect, xRadius: 4, yRadius: 4)
        outerPath.lineWidth = 2.5
        strokeColor.withAlphaComponent(0.95).setStroke()
        outerPath.stroke()

        let innerPath = NSBezierPath(roundedRect: targetRect.insetBy(dx: -1.5, dy: -1.5), xRadius: 5, yRadius: 5)
        innerPath.lineWidth = 1.0
        NSColor.white.withAlphaComponent(0.7).setStroke()
        innerPath.stroke()
    }
}

// MARK: - Floating Panel Subclasses

private final class LongCaptureFloatingPanel: NSPanel {
    var shortcutHandler: ((LumaShortcut) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let shortcut = matchShortcut(event) {
            shortcutHandler?(shortcut)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let shortcut = matchShortcut(event) {
            shortcutHandler?(shortcut)
        } else {
            super.keyDown(with: event)
        }
    }

    private func matchShortcut(_ event: NSEvent) -> LumaShortcut? {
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

private final class LongCaptureFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@available(macOS 26.0, *)
private final class LongCaptureFirstMouseGlassView: NSGlassEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct LongCaptureLegacyMaterialBackground: NSViewRepresentable {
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

private struct LongCaptureLegacyChromeModifier: ViewModifier {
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

// MARK: - Live Side Preview ViewModel & View (Matches CaptureResultToolbar Liquid Glass Style)

@MainActor
private final class LongCapturePreviewViewModel: ObservableObject {
    let guide = FeatureGuide(.longCapture)
    enum ScrollEdge {
        case top
        case bottom
    }

    @Published var previewImage: NSImage?
    @Published var horizontal = false
    @Published var pixelWidth: Int = 0
    @Published var pixelHeight: Int = 0
    @Published var lengthMultiplier: Double = 1.0
    @Published var viewportStart: Double = 0
    @Published var viewportEnd: Double = 1
    @Published var state: LongCaptureVisualState = .capturing
    @Published var statusBanner: String?
    @Published var isPaused: Bool = false
    @Published var compactButtons: Bool = false
    @Published var scrollEdge: ScrollEdge = .bottom
    @Published var scrollPulse: Int = 0

    var onAction: ((LongCaptureCompletionAction) -> Void)?
    var onTogglePause: (() -> Void)?
    var onToggleAxis: (() -> Void)?
    var onReset: (() -> Void)?
    var onCancel: (() -> Void)?
}

private struct LongCaptureSidePreviewView: View {
    @ObservedObject var viewModel: LongCapturePreviewViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var closeHovered = false
    @State private var pauseHovered = false
    @State private var resetHovered = false

    private var statusDotColor: Color {
        switch viewModel.state {
        case .capturing: return Color(nsColor: .systemGreen)
        case .warning: return Color(nsColor: .systemOrange)
        case .paused: return .secondary
        }
    }

    var body: some View {
        ZStack {
            if #unavailable(macOS 26.0) {
                LongCaptureLegacyMaterialBackground()
            }

            VStack(spacing: 10) {
                headerRow
                    .guideTarget(.header, in: viewModel.guide)
                    .zIndex(1)
                imagePreviewStage
                    .guideTarget(.image, in: viewModel.guide)
                actionToolbar
                    .guideTarget(.actions, in: viewModel.guide)
                    .zIndex(2)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .modifier(LongCaptureLegacyChromeModifier(colorScheme: colorScheme))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6.5, height: 6.5)

            Button {
                viewModel.onToggleAxis?()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: viewModel.horizontal ? "arrow.left.and.right" : "arrow.up.and.down")
                    if !viewModel.compactButtons { Text(L10n.text("长截图")) }
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .disabled(viewModel.lengthMultiplier > 1)
            .accessibilityLabel(viewModel.horizontal ? L10n.text("横向长截图") : L10n.text("纵向长截图"))
            .help(viewModel.lengthMultiplier > 1 ? L10n.text("重置后可切换拼接方向") : L10n.text("切换横向或纵向拼接"))

            Text("·")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)

            Text("\(viewModel.pixelWidth) × \(viewModel.pixelHeight)")
                .font(.system(size: 11.5, weight: .regular, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if !viewModel.compactButtons && viewModel.lengthMultiplier > 1.05 {
                Text(String(format: "%.1f×", viewModel.lengthMultiplier))
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07))
                    )
            }

            Spacer(minLength: 4)

            FeatureGuideButton(guide: viewModel.guide)

            Button {
                viewModel.onTogglePause?()
            } label: {
                Image(systemName: viewModel.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(pauseHovered ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(pauseHovered ? 0.10 : 0.0))
                    )
            }
            .buttonStyle(.plain)
            .onHover { pauseHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: pauseHovered)
            .help(viewModel.isPaused ? L10n.text("继续拼接") : L10n.text("暂停拼接"))

            Button {
                viewModel.onReset?()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(resetHovered ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(resetHovered ? 0.10 : 0.0))
                    )
            }
            .buttonStyle(.plain)
            .onHover { resetHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: resetHovered)
            .help(L10n.text("重置为当前画面"))

            Button {
                viewModel.onCancel?()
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
            .help(L10n.text("取消 (Esc)"))
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    private func viewportOverlay(horizontal: Bool) -> some View {
        GeometryReader { geo in
            let span = horizontal ? geo.size.width : geo.size.height
            let offset = span * viewModel.viewportStart
            let length = max(10, span * (viewModel.viewportEnd - viewModel.viewportStart))
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.55 : 0.85), lineWidth: 1.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
                .frame(width: horizontal ? length : geo.size.width, height: horizontal ? geo.size.height : length)
                .offset(x: horizontal ? offset : 0, y: horizontal ? 0 : offset)
        }
    }

    private var imagePreviewStage: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark ? Color.black.opacity(0.20) : Color.black.opacity(0.035))

            ScrollViewReader { proxy in
                let horizontal = viewModel.horizontal
                ScrollView(horizontal ? .horizontal : .vertical, showsIndicators: true) {
                    let layout = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                    layout {
                        Color.clear.frame(width: 1, height: 1).id("long-preview-top")
                        if let image = viewModel.previewImage {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: horizontal ? nil : .infinity, maxHeight: horizontal ? .infinity : nil)
                                .overlay {
                                    if viewModel.lengthMultiplier > 1.05 {
                                        viewportOverlay(horizontal: horizontal)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .padding(4)
                        }
                        Color.clear.frame(width: 1, height: 1).id("long-preview-bottom")
                    }
                }
                .onChange(of: viewModel.scrollPulse) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(
                            viewModel.scrollEdge == .bottom ? "long-preview-bottom" : "long-preview-top",
                            anchor: viewModel.scrollEdge == .bottom ? (horizontal ? .trailing : .bottom) : (horizontal ? .leading : .top)
                        )
                    }
                }
            }

            if let banner = viewModel.statusBanner {
                Text(banner)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(viewModel.state == .warning ? Color(nsColor: .systemOrange) : .primary.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.72) : Color.white.opacity(0.88))
                    )
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
            } else if viewModel.lengthMultiplier <= 1.02 {
                Text(viewModel.horizontal ? L10n.text("在蓝框内左右滚动即可拼接") : L10n.text("在蓝框内上下滚动即可拼接"))
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.82))
                    )
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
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
            LongCaptureSVGActionButton(
                icon: .pin,
                title: viewModel.compactButtons ? nil : L10n.text("贴图"),
                tooltip: L10n.text("贴图 (⌘P)")
            ) {
                viewModel.onAction?(.pin)
            }

            LongCaptureSVGActionButton(
                icon: .copy,
                title: viewModel.compactButtons ? nil : L10n.text("复制"),
                tooltip: L10n.text("复制 (⌘C)")
            ) {
                viewModel.onAction?(.copy)
            }

            LongCaptureSVGActionButton(
                icon: .save,
                title: viewModel.compactButtons ? nil : L10n.text("保存"),
                tooltip: L10n.text("保存 (⌘S)")
            ) {
                viewModel.onAction?(.save)
            }

            LongCaptureSVGActionButton(
                icon: .ocr,
                title: viewModel.compactButtons ? nil : L10n.text("提取文字"),
                tooltip: L10n.text("提取文字 (⌘O)")
            ) {
                viewModel.onAction?(.ocr)
            }

            LongCaptureSVGActionButton(
                icon: .translate,
                title: viewModel.compactButtons ? nil : L10n.text("翻译"),
                tooltip: L10n.text("翻译 (⌘T)")
            ) {
                viewModel.onAction?(.translate)
            }
        }
        .frame(height: 36)
    }
}

/// Restrained, borderless SVG action button matching CaptureResultToolbar's Liquid Glass chrome.
private struct LongCaptureSVGActionButton: View {
    let icon: ToolbarSVGIcon
    let title: String?
    let tooltip: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var hoverFillColor: Color {
        guard isHovered else { return Color.clear }
        return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.075)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SVGIconView(icon: icon, size: 15, lineWidth: 1.7)
                    .foregroundStyle(Color.primary.opacity(isHovered ? 1.0 : 0.86))

                if let title {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(isHovered ? 1.0 : 0.82))
                        .fixedSize(horizontal: true, vertical: false)
                        .lineLimit(1)
                }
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
        .help(tooltip)
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}
