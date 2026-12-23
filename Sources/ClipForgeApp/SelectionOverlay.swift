import AppKit
import ClipForgeCore

@MainActor
final class SelectionOverlayController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var continuation: CheckedContinuation<CGRect, Error>?
    private var didPushCrosshairCursor = false

    static func select(screenFrame: CGRect, frozenImage: CGImage? = nil) async throws -> CGRect {
        let controller = SelectionOverlayController()
        return try await controller.present(screenFrame: screenFrame, frozenImage: frozenImage)
    }

    private func present(screenFrame: CGRect, frozenImage: CGImage?) async throws -> CGRect {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGRect, Error>) in
            self.continuation = continuation

            let panel = KeyableSelectionOverlayPanel(
                contentRect: screenFrame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isReleasedWhenClosed = false
            panel.delegate = self

            let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: screenFrame.size))
            view.frozenImage = frozenImage
            view.onComplete = { [weak self] rect in
                self?.finish(with: rect)
            }
            view.onCancel = { [weak self] in
                self?.finish(with: CaptureError.cancelled)
            }
            panel.contentView = view
            self.panel = panel
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
            panel.makeFirstResponder(view)
            panel.invalidateCursorRects(for: view)
            if !self.didPushCrosshairCursor {
                NSCursor.crosshair.push()
                self.didPushCrosshairCursor = true
            }
            NSCursor.crosshair.set()
        }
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
        if didPushCrosshairCursor {
            NSCursor.pop()
            didPushCrosshairCursor = false
        }
        let panel = self.panel
        self.panel = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
    }
}

private final class KeyableSelectionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class SelectionOverlayView: NSView {
    var frozenImage: CGImage?
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: CGPoint?
    private var selection = CGRect.zero

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Self.drawBackground(in: context, bounds: bounds, selection: selection, frozenImage: frozenImage)

        guard selection.isEmpty == false else { return }
        NSColor.systemBlue.setStroke()
        let path = NSBezierPath(rect: selection)
        path.lineWidth = 2
        path.stroke()

        let label = "\(Int(selection.width)) × \(Int(selection.height))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.systemBlue
        ]
        let size = (label as NSString).size(withAttributes: attributes)
        let labelRect = CGRect(
            x: selection.minX,
            y: max(0, selection.minY - size.height - 6),
            width: size.width + 10,
            height: size.height + 4
        )
        (label as NSString).draw(in: labelRect.insetBy(dx: 5, dy: 2), withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.crosshair.set()
        startPoint = convert(event.locationInWindow, from: nil)
        selection = .zero
        needsDisplay = true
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
        needsDisplay = true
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
