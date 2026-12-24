import AppKit
import ClipForgeCore
import QuartzCore

struct WindowCaptureCandidate: Sendable, Equatable {
    let id: UInt32
    let frame: CGRect
    let title: String
    let applicationName: String
    let layer: Int

    func appKitFrame(primaryMaxY: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryMaxY - frame.maxY, width: frame.width, height: frame.height)
    }

    func localized(to screen: CGRect, primaryMaxY: CGFloat) -> Self? {
        let global = appKitFrame(primaryMaxY: primaryMaxY)
        guard global.intersects(screen) else { return nil }
        return Self(id: id, frame: global.offsetBy(dx: -screen.minX, dy: -screen.minY),
                    title: title, applicationName: applicationName, layer: layer)
    }
}

@MainActor
final class WindowSelectionOverlayController {
    private var panels: [NSPanel] = []
    private var continuation: CheckedContinuation<UInt32, Error>?
    private var didPushCrosshairCursor = false
    private var observers: [NSObjectProtocol] = []
    private let escapeMonitor = OverlayEscapeMonitor()

    static func select(
        candidates: [WindowCaptureCandidate],
        frozenImages: [CGDirectDisplayID: CGImage] = [:]
    ) async throws -> UInt32 {
        guard candidates.isEmpty == false else {
            throw CaptureError.unavailable("没有找到可选窗口。")
        }
        let controller = WindowSelectionOverlayController()
        return try await controller.present(candidates: candidates, frozenImages: frozenImages)
    }

    static func makeOverlayPanel(contentRect: CGRect) -> NSPanel {
        let panel = KeyableWindowOverlayPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func present(
        candidates: [WindowCaptureCandidate],
        frozenImages: [CGDirectDisplayID: CGImage]
    ) async throws -> UInt32 {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw CaptureError.unavailable("没有找到可用显示器。") }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt32, Error>) in
            self.continuation = continuation
            let mouseLocation = NSEvent.mouseLocation
            // A single spanning window is clipped when displays have separate Spaces.
            panels = screens.map { screen in
                let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                    ?? CGMainDisplayID()
                let local = candidates.compactMap { $0.localized(to: screen.frame, primaryMaxY: primary.frame.maxY) }
                let initialPoint: CGPoint? = screen.frame.contains(mouseLocation)
                    ? CGPoint(x: mouseLocation.x - screen.frame.minX, y: mouseLocation.y - screen.frame.minY)
                    : nil
                return makePanel(
                    frame: screen.frame,
                    candidates: local,
                    initialMousePoint: initialPoint,
                    frozenImage: frozenImages[displayID]
                )
            }

            installActivationObservers()
            escapeMonitor.start { [weak self] in
                self?.finish(.failure(CaptureError.cancelled))
            }
            applyCrosshairCursor()

            for panel in panels { panel.orderFrontRegardless() }
            let focused = panels.first { $0.frame.contains(mouseLocation) } ?? panels.first
            focused?.makeKey()
            if let focusedView = focused?.contentView {
                focused?.makeFirstResponder(focusedView)
            }
            applyCrosshairCursor()

            DispatchQueue.main.async { [weak self] in
                self?.applyCrosshairCursor()
            }
        }
    }

    private func installActivationObservers() {
        let center = NotificationCenter.default
        observers = panels.map { panel in
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyCrosshairCursor()
                }
            }
        }
    }

    private func applyCrosshairCursor() {
        guard panels.isEmpty == false else { return }
        if !didPushCrosshairCursor {
            NSCursor.crosshair.push()
            didPushCrosshairCursor = true
        }
        for panel in panels {
            if let view = panel.contentView {
                panel.invalidateCursorRects(for: view)
            }
        }
        NSCursor.crosshair.set()
    }

    private func makePanel(
        frame: CGRect,
        candidates: [WindowCaptureCandidate],
        initialMousePoint: CGPoint?,
        frozenImage: CGImage?
    ) -> NSPanel {
        let panel = Self.makeOverlayPanel(contentRect: frame)
        let view = WindowSelectionOverlayView(
            frame: CGRect(origin: .zero, size: frame.size),
            candidates: candidates,
            initialMousePoint: initialMousePoint,
            frozenImage: frozenImage
        )
        view.onSelect = { [weak self] id in self?.finish(.success(id)) }
        view.onCancel = { [weak self] in self?.finish(.failure(CaptureError.cancelled)) }
        panel.contentView = view
        panel.makeFirstResponder(view)
        return panel
    }

    private func finish(_ result: Result<UInt32, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        escapeMonitor.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        if didPushCrosshairCursor {
            NSCursor.pop()
            didPushCrosshairCursor = false
        }
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        continuation.resume(with: result)
    }
}

private final class KeyableWindowOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class WindowSelectionOverlayView: NSView {
    private let candidates: [WindowCaptureCandidate]
    private var hoveredID: UInt32? {
        didSet {
            if hoveredID != oldValue {
                highlightView.hoveredID = hoveredID
            }
        }
    }
    var frozenImage: CGImage? {
        didSet {
            updateFrozenImageLayer()
        }
    }
    var hasVisibleFrozenImage: Bool {
        frozenLayer.isHidden == false && frozenLayer.contents != nil
    }
    var onSelect: ((UInt32) -> Void)?
    var onCancel: (() -> Void)?

    private let frozenLayer = CALayer()
    private let highlightView: WindowSelectionHighlightView

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull()
    ]

    init(
        frame: CGRect,
        candidates: [WindowCaptureCandidate],
        initialMousePoint: CGPoint? = nil,
        frozenImage: CGImage? = nil
    ) {
        let sorted = candidates.sorted { $0.layer > $1.layer }
        self.candidates = sorted
        self.frozenImage = frozenImage
        self.highlightView = WindowSelectionHighlightView(
            frame: CGRect(origin: .zero, size: frame.size),
            candidates: sorted
        )
        super.init(frame: frame)
        setupLayers()
        if let initialMousePoint {
            let initialID = candidate(at: initialMousePoint)?.id
            self.hoveredID = initialID
            self.highlightView.hoveredID = initialID
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupLayers() {
        wantsLayer = true
        guard let rootLayer = layer else { return }
        rootLayer.actions = Self.disabledActions

        frozenLayer.actions = Self.disabledActions
        frozenLayer.contentsGravity = .resize
        frozenLayer.zPosition = 0
        rootLayer.addSublayer(frozenLayer)

        highlightView.autoresizingMask = [.width, .height]
        highlightView.wantsLayer = true
        highlightView.layer?.zPosition = 1
        highlightView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        addSubview(highlightView)

        updateLayerGeometry()
        updateFrozenImageLayer()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        frozenLayer.contentsScale = scale
        window?.invalidateCursorRects(for: self)
        NSCursor.crosshair.set()
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenLayer.frame = bounds
        highlightView.frame = bounds
        CATransaction.commit()
    }

    private func updateFrozenImageLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenLayer.contents = frozenImage
        frozenLayer.isHidden = (frozenImage == nil)
        CATransaction.commit()
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.crosshair.set()
        let point = convert(event.locationInWindow, from: nil)
        let nextID = candidate(at: point)?.id
        if nextID != hoveredID {
            hoveredID = nextID
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredID != nil {
            hoveredID = nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.crosshair.set()
        let point = convert(event.locationInWindow, from: nil)
        guard let candidate = candidate(at: point) else { return }
        onSelect?(candidate.id)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    private func candidate(at point: CGPoint) -> WindowCaptureCandidate? {
        candidates.first { $0.frame.contains(point) }
    }
}

private final class WindowSelectionHighlightView: NSView {
    private let candidates: [WindowCaptureCandidate]
    var hoveredID: UInt32? {
        didSet {
            if hoveredID != oldValue {
                needsDisplay = true
            }
        }
    }

    init(frame: CGRect, candidates: [WindowCaptureCandidate]) {
        self.candidates = candidates
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        for candidate in candidates {
            let isHovered = candidate.id == hoveredID
            let fill = isHovered ? NSColor.systemBlue.withAlphaComponent(0.22) : NSColor.white.withAlphaComponent(0.05)
            fill.setFill()
            candidate.frame.fill()

            let stroke = isHovered ? NSColor.systemBlue : NSColor.white.withAlphaComponent(0.7)
            stroke.setStroke()
            let path = NSBezierPath(rect: candidate.frame)
            path.lineWidth = isHovered ? 3 : 1
            path.stroke()

            if isHovered {
                let label = candidate.applicationName.isEmpty ? candidate.title : "\(candidate.applicationName) · \(candidate.title)"
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.white,
                    .backgroundColor: NSColor.systemBlue
                ]
                (label as NSString).draw(
                    at: CGPoint(x: candidate.frame.minX + 6, y: candidate.frame.maxY - 22),
                    withAttributes: attributes
                )
            }
        }
    }
}
