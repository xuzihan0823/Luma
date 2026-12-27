import AppKit
import LumaCore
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

enum RegionSelection: Sendable, Equatable {
    case rectangle(CGRect)
    case window(RegionWindowTarget)
}

@MainActor
final class SelectionOverlayController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private weak var overlayView: SelectionOverlayView?
    private var continuation: CheckedContinuation<RegionSelection, Error>?
    private var windowTask: Task<Void, Never>?
    private var didPushCrosshairCursor = false
    private var observers: [NSObjectProtocol] = []
    private let escapeMonitor = OverlayEscapeMonitor()

    // Long capture and recording use transparent overlays and always require a rectangle.
    static func select(screenFrame: CGRect) async throws -> CGRect {
        let result = try await SelectionOverlayController().present(screenFrame: screenFrame, frozenImage: nil, showHint: false)
        guard case let .rectangle(rect) = result else { throw CaptureError.cancelled }
        return rect
    }

    static func selectRegion(screenFrame: CGRect, frozenImage: CGImage, showHint: Bool) async throws -> RegionSelection {
        try await SelectionOverlayController().present(screenFrame: screenFrame, frozenImage: frozenImage, showHint: showHint)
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

    private func present(screenFrame: CGRect, frozenImage: CGImage?, showHint: Bool) async throws -> RegionSelection {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RegionSelection, Error>) in
            self.continuation = continuation

            let panel = Self.makeOverlayPanel(contentRect: screenFrame)
            panel.delegate = self

            let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: screenFrame.size))
            view.frozenImage = frozenImage
            if showHint { view.showGuideHint() }
            view.onComplete = { [weak self] selection in
                self?.finish(with: selection)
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

            // The frozen overlay is usable even when WindowServer is slow or returns no windows.
            if frozenImage != nil {
                windowTask = Task { [weak view] in
                    guard !Task.isCancelled, let primaryMaxY = NSScreen.screens.first?.frame.maxY else { return }
                    let targets = await RegionWindowTarget.load(screen: screenFrame, primaryMaxY: primaryMaxY)
                    guard !Task.isCancelled, let view, let panel = view.window else { return }
                    view.installWindowTargets(targets, at: panel.mouseLocationOutsideOfEventStream)
                }
            }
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

    private func finish(with selection: RegionSelection) {
        guard let continuation else { return }
        self.continuation = nil
        hidePanel()
        continuation.resume(returning: selection)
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
        windowTask?.cancel()
        windowTask = nil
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
    var onComplete: ((RegionSelection) -> Void)?
    var onCancel: (() -> Void)?

    private var windowTargets: [RegionWindowTarget] = []
    private(set) var hoveredWindow: RegionWindowTarget?
    private var clearHighlightTask: Task<Void, Never>?
    private var startPoint: CGPoint?
    private var selection = CGRect.zero

    private let frozenLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let sizeLabel = NSTextField(labelWithString: "")
    private(set) var guideHint: NSView?

    func showGuideHint() {
        let label = NSTextField(labelWithString: L10n.text("2 / 4     单击截取窗口，拖动自由框选     Esc 取消"))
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

    func installWindowTargets(_ targets: [RegionWindowTarget], at point: CGPoint) {
        guard frozenImage != nil, startPoint == nil else { return }
        windowTargets = targets
        highlightWindow(at: point)
    }

    private func highlightWindow(at point: CGPoint?, animated: Bool = false) {
        guard startPoint == nil, !windowTargets.isEmpty else { return }
        let target = point.flatMap { position in windowTargets.first { $0.frame.contains(position) } }
        guard target != hoveredWindow || !animated else { return }
        hoveredWindow = target
        clearHighlightTask?.cancel()
        clearHighlightTask = nil

        let moving = animated && !selection.isEmpty && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if moving, target == nil {
            // Bridge small desktop gaps visually. Hit testing already sees empty space.
            clearHighlightTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.highlightWindow(at: nil)
            }
            return
        }

        let next = target?.frame ?? .zero
        if moving {
            if next != selection { animateWindowHighlight(to: next) }
            return
        }

        // Settle immediately on mouse down. Capture always uses the actual hit, never the animated path.
        if !selection.isEmpty {
            borderLayer.removeAnimation(forKey: "windowSnap")
            dimLayer.removeAnimation(forKey: "windowSnap")
            sizeLabel.layer?.removeAnimation(forKey: "windowSnap")
        }
        if selection != next {
            selection = next
            updateSelectionLayers()
        }
    }

    private func animateWindowHighlight(to next: CGRect) {
        // Start at the visible geometry, even if a previous transition is still running.
        let border = borderLayer.presentation()?.path ?? borderLayer.path
        let mask = dimLayer.presentation()?.path ?? dimLayer.path
        let label = sizeLabel.layer
        let position = label?.presentation()?.position ?? label?.position
        selection = next
        updateSelectionLayers()
        func move(_ layer: CALayer, _ key: String, from: Any?, to: Any?) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = 0.14
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: "windowSnap")
        }
        move(borderLayer, "path", from: border, to: borderLayer.path)
        move(dimLayer, "path", from: mask, to: dimLayer.path)
        if let label, let position {
            move(label, "position", from: NSValue(point: position), to: NSValue(point: label.position))
        }
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.crosshair.set()
        highlightWindow(at: convert(event.locationInWindow, from: nil), animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        highlightWindow(at: nil)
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
        let point = convert(event.locationInWindow, from: nil)
        highlightWindow(at: point)
        startPoint = point
    }

    override func mouseDragged(with event: NSEvent) {
        NSCursor.crosshair.set()
        updateDrag(to: convert(event.locationInWindow, from: nil))
    }

    private func updateDrag(to current: CGPoint) {
        guard let startPoint else { return }
        if hoveredWindow != nil {
            // Tolerate a small amount of click jitter. Once dragging, never re-snap on release.
            guard max(abs(current.x - startPoint.x), abs(current.y - startPoint.y)) >= 3 else { return }
            hoveredWindow = nil
        }
        let rect = CGRect(
            x: min(startPoint.x, current.x),
            y: min(startPoint.y, current.y),
            width: abs(current.x - startPoint.x),
            height: abs(current.y - startPoint.y)
        ).intersection(bounds)
        guard rect != selection else { return }
        selection = rect
        updateSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard startPoint != nil else { return }
        if frozenImage != nil { updateDrag(to: convert(event.locationInWindow, from: nil)) }
        startPoint = nil
        if let hoveredWindow {
            onComplete?(.window(hoveredWindow))
            return
        }
        guard selection.width >= 2, selection.height >= 2 else {
            onCancel?()
            return
        }
        onComplete?(.rectangle(selection))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}
