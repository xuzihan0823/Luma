import AppKit
import ClipForgeCore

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

    static func select(candidates: [WindowCaptureCandidate]) async throws -> UInt32 {
        guard candidates.isEmpty == false else {
            throw CaptureError.unavailable("没有找到可选窗口。")
        }
        let controller = WindowSelectionOverlayController()
        return try await controller.present(candidates: candidates)
    }

    private func present(candidates: [WindowCaptureCandidate]) async throws -> UInt32 {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw CaptureError.unavailable("没有找到可用显示器。") }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt32, Error>) in
            self.continuation = continuation
            // A single spanning window is clipped when displays have separate Spaces.
            panels = screens.map { screen in
                let local = candidates.compactMap { $0.localized(to: screen.frame, primaryMaxY: primary.frame.maxY) }
                return makePanel(frame: screen.frame, candidates: local)
            }
            NSApp.activate(ignoringOtherApps: true)
            for panel in panels { panel.orderFrontRegardless() }
            let focused = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            focused?.makeKey()
        }
    }

    private func makePanel(frame: CGRect, candidates: [WindowCaptureCandidate]) -> NSPanel {
        let panel = KeyableWindowOverlayPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false
        let view = WindowSelectionOverlayView(frame: CGRect(origin: .zero, size: frame.size), candidates: candidates)
        view.onSelect = { [weak self] id in self?.finish(.success(id)) }
        view.onCancel = { [weak self] in self?.finish(.failure(CaptureError.cancelled)) }
        panel.contentView = view
        panel.makeFirstResponder(view)
        return panel
    }

    private func finish(_ result: Result<UInt32, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        continuation.resume(with: result)
    }
}

private final class KeyableWindowOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class WindowSelectionOverlayView: NSView {
    private let candidates: [WindowCaptureCandidate]
    private var hoveredID: UInt32?
    var onSelect: ((UInt32) -> Void)?
    var onCancel: (() -> Void)?

    init(frame: CGRect, candidates: [WindowCaptureCandidate]) {
        self.candidates = candidates.sorted { $0.layer > $1.layer }
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hoveredID = candidate(at: point)?.id
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoveredID = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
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

    private func candidate(at point: CGPoint) -> WindowCaptureCandidate? {
        candidates.first { $0.frame.contains(point) }
    }
}
