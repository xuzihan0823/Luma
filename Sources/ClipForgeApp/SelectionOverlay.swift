import AppKit
import ClipForgeCore
import QuartzCore

@MainActor
final class OverlayEscapeMonitor {
    private var localMonitor: Any?
    private var globalMonitor: Any?

    var isActive: Bool {
        localMonitor != nil || globalMonitor != nil
    }

    func start(onEscape: @escaping @MainActor () -> Void) {
        stop()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            MainActor.assumeIsolated {
                onEscape()
            }
            return nil
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in
                onEscape()
            }
        }
    }

    func stop() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }
}

// A nonactivating panel can become key before WindowServer hands it the pointer.
// Reusing the same cursor then only updates AppKit's cached state. Reapply a
// fresh instance once after presentation, without activating the app.
@MainActor
func refreshOverlayCrosshair(on panel: NSPanel) {
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak panel] in
        guard let panel, panel.isVisible, panel.frame.contains(NSEvent.mouseLocation) else { return }
        let crosshair = NSCursor.crosshair
        NSCursor(image: crosshair.image, hotSpot: crosshair.hotSpot).set()
    }
}

@MainActor
final class SelectionOverlayController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private weak var overlayView: SelectionOverlayView?
    private var continuation: CheckedContinuation<CGRect, Error>?
    private var didPushCrosshairCursor = false
    private var observers: [NSObjectProtocol] = []
    private let escapeMonitor = OverlayEscapeMonitor()

    static func select(screenFrame: CGRect, frozenImage: CGImage? = nil, showHint: Bool = false) async throws -> CGRect {
        let controller = SelectionOverlayController()
        return try await controller.present(screenFrame: screenFrame, frozenImage: frozenImage, showHint: showHint)
    }

    static func makeOverlayPanel(contentRect: CGRect) -> NSPanel {
        let panel = KeyableSelectionOverlayPanel(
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
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func present(screenFrame: CGRect, frozenImage: CGImage?, showHint: Bool) async throws -> CGRect {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGRect, Error>) in
            self.continuation = continuation

            let panel = Self.makeOverlayPanel(contentRect: screenFrame)
            panel.delegate = self

            let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: screenFrame.size))
            view.frozenImage = frozenImage
            if showHint { view.showGuideHint() }
            view.onComplete = { [weak self] rect in
                self?.finish(with: rect)
            }
            view.onCancel = { [weak self] in
                self?.finish(with: CaptureError.cancelled)
            }
            panel.contentView = view
            self.panel = panel
            self.overlayView = view

            installActivationObservers(for: panel)
            escapeMonitor.start { [weak self] in
                self?.finish(with: CaptureError.cancelled)
            }

            panel.orderFrontRegardless()
            panel.makeKey()
            panel.makeFirstResponder(view)
            applyCrosshairCursor()

            refreshOverlayCrosshair(on: panel)
        }
    }

    private func installActivationObservers(for panel: NSPanel) {
        let center = NotificationCenter.default
        let becameKey = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyCrosshairCursor()
            }
        }
        observers = [becameKey]
    }

    private func applyCrosshairCursor() {
        guard let panel, let view = overlayView else { return }
        if !didPushCrosshairCursor {
            NSCursor.crosshair.push()
            didPushCrosshairCursor = true
        }
        panel.invalidateCursorRects(for: view)
        NSCursor.crosshair.set()
    }

    private func finish(with rect: CGRect) {
        guard let continuation else { return }
        self.continuation = nil
        hidePanel()

        guard rect.width >= 2, rect.height >= 2 else {
            continuation.resume(throwing: CaptureError.cancelled)
            return
        }
        continuation.resume(returning: rect)
    }

    private func finish(with error: Error) {
        guard let continuation else { return }
        self.continuation = nil
        hidePanel()
        continuation.resume(throwing: error)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: CaptureError.cancelled)
    }

    private func hidePanel() {
        escapeMonitor.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()

        if didPushCrosshairCursor {
            NSCursor.pop()
            didPushCrosshairCursor = false
        }
        let panel = self.panel
        self.panel = nil
        self.overlayView = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
    }
}

private final class KeyableSelectionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class SelectionOverlayView: NSView {
    var frozenImage: CGImage? {
        didSet {
            updateFrozenImageLayer()
        }
    }
    var hasVisibleFrozenImage: Bool {
        frozenLayer.isHidden == false && frozenLayer.contents != nil
    }
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: CGPoint?
    private var selection = CGRect.zero

    private let frozenLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let sizeLabel = NSTextField(labelWithString: "")
    private(set) var guideHint: NSView?

    func showGuideHint() {
        let label = NSTextField(labelWithString: "2 / 4     拖动鼠标框选，松开完成截图     Esc 取消")
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.sizeToFit()
        let size = CGSize(width: label.frame.width + 44, height: label.frame.height + 24)
        let frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height - 60,
                           width: size.width, height: size.height)
        let hint = NSView(frame: frame)
        hint.wantsLayer = true
        hint.layer?.zPosition = 10
        hint.layer?.cornerRadius = size.height / 2
        hint.layer?.masksToBounds = true
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: hint.bounds)
            glass.cornerRadius = size.height / 2
            hint.addSubview(glass)
        } else {
            let effect = NSVisualEffectView(frame: hint.bounds)
            effect.material = .hudWindow
            effect.state = .active
            hint.addSubview(effect)
        }
        label.setFrameOrigin(CGPoint(x: 22, y: 12))
        hint.addSubview(label)
        guideHint = hint
        addSubview(hint)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if guideHint != nil, frame.contains(point) { return self }
        return super.hitTest(point)
    }

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "contents": NSNull(),
        "path": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull()
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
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

        dimLayer.actions = Self.disabledActions
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = CGColor(gray: 0, alpha: 0.32)
        dimLayer.zPosition = 1

        borderLayer.actions = Self.disabledActions
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.systemBlue.cgColor
        borderLayer.lineWidth = 2
        borderLayer.zPosition = 2

        rootLayer.addSublayer(frozenLayer)
        rootLayer.addSublayer(dimLayer)
        rootLayer.addSublayer(borderLayer)

        sizeLabel.wantsLayer = true
        sizeLabel.layer?.zPosition = 10
        sizeLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        sizeLabel.textColor = .white
        sizeLabel.backgroundColor = .systemBlue
        sizeLabel.drawsBackground = true
        sizeLabel.alignment = .center
        sizeLabel.isHidden = true
        addSubview(sizeLabel)

        updateLayerGeometry()
        updateFrozenImageLayer()
        updateSelectionLayers()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
        updateSelectionLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        frozenLayer.contentsScale = scale
        dimLayer.contentsScale = scale
        borderLayer.contentsScale = scale
        window?.invalidateCursorRects(for: self)
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenLayer.frame = bounds
        dimLayer.frame = bounds
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    private func updateFrozenImageLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenLayer.contents = frozenImage
        frozenLayer.isHidden = (frozenImage == nil)
        CATransaction.commit()
    }

    private func updateSelectionLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if !selection.isEmpty {
            dimPath.addRect(selection)
        }
        dimLayer.path = dimPath

        if selection.isEmpty {
            borderLayer.path = nil
            borderLayer.isHidden = true
            sizeLabel.isHidden = true
        } else {
            borderLayer.path = CGPath(rect: selection, transform: nil)
            borderLayer.isHidden = false

            let text = " \(Int(selection.width)) × \(Int(selection.height)) "
            sizeLabel.stringValue = text
            sizeLabel.sizeToFit()
            let labelSize = CGSize(
                width: ceil(sizeLabel.frame.width) + 6,
                height: ceil(sizeLabel.frame.height) + 4
            )
            let x = min(max(0, selection.minX), max(0, bounds.width - labelSize.width))
            let y = max(0, selection.minY - labelSize.height - 6)
            sizeLabel.frame = CGRect(origin: CGPoint(x: x, y: y), size: labelSize)
            sizeLabel.isHidden = false
        }

        CATransaction.commit()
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
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    static func drawBackground(in context: CGContext, bounds: CGRect, selection: CGRect, frozenImage: CGImage?) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clear(bounds)
        if let frozenImage { context.draw(frozenImage, in: bounds) }
        context.beginPath()
        context.addRect(bounds)
        if !selection.isEmpty { context.addRect(selection) }
        context.setFillColor(gray: 0, alpha: 0.32)
        context.fillPath(using: .evenOdd)
    }

    override func mouseDown(with event: NSEvent) {
        guideHint?.removeFromSuperview()
        guideHint = nil
        NSCursor.crosshair.set()
        startPoint = convert(event.locationInWindow, from: nil)
        selection = .zero
        updateSelectionLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        NSCursor.crosshair.set()
        guard let startPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        selection = CGRect(
            x: min(startPoint.x, current.x),
            y: min(startPoint.y, current.y),
            width: abs(current.x - startPoint.x),
            height: abs(current.y - startPoint.y)
        ).intersection(bounds)
        updateSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard selection.width >= 2, selection.height >= 2 else {
            onCancel?()
            return
        }
        onComplete?(selection)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}
