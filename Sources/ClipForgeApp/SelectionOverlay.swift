import AppKit
import ClipForgeCore

@MainActor
final class SelectionOverlayController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var continuation: CheckedContinuation<CGRect, Error>?

    static func select(screenFrame: CGRect) async throws -> CGRect {
        let controller = SelectionOverlayController()
        return try await controller.present(screenFrame: screenFrame)
    }

    private func present(screenFrame: CGRect) async throws -> CGRect {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGRect, Error>) in
            self.continuation = continuation

            let panel = NSPanel(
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
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            panel.delegate = self

            let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: screenFrame.size))
            view.onComplete = { [weak self] rect in
                self?.finish(with: rect)
            }
            view.onCancel = { [weak self] in
                self?.finish(with: CaptureError.cancelled)
            }
            panel.contentView = view
            self.panel = panel
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            view.window?.makeFirstResponder(view)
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
        let panel = self.panel
        self.panel = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
    }
}

private final class SelectionOverlayView: NSView {
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: CGPoint?
    private var selection = CGRect.zero

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.32).setFill()
        dirtyRect.fill()

        guard selection.isEmpty == false else { return }
        NSColor.clear.setFill()
        selection.fill(using: .copy)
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
        startPoint = convert(event.locationInWindow, from: nil)
        selection = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        selection = CGRect(
            x: min(startPoint.x, current.x),
            y: min(startPoint.y, current.y),
            width: abs(current.x - startPoint.x),
            height: abs(current.y - startPoint.y)
        )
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
