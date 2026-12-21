import AppKit
import ClipForgeCore

struct WindowCaptureCandidate: Sendable, Equatable {
    let id: UInt32
    let frame: CGRect
    let title: String
    let applicationName: String
    let layer: Int
}

@MainActor
final class WindowSelectionOverlayController {
    private var panel: NSPanel?
    private var continuation: CheckedContinuation<UInt32, Error>?

    static func select(candidates: [WindowCaptureCandidate]) async throws -> UInt32 {
        guard candidates.isEmpty == false else {
            throw CaptureError.unavailable("没有找到可选窗口。")
        }
        let controller = WindowSelectionOverlayController()
        return try await controller.present(candidates: candidates)
    }

    private func present(candidates: [WindowCaptureCandidate]) async throws -> UInt32 {
        let union = candidates.reduce(CGRect.null) { $0.union($1.frame) }
        guard union.isNull == false, union.isEmpty == false else {
            throw CaptureError.unavailable("窗口坐标无效。")
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt32, Error>) in
            self.continuation = continuation
            let panel = NSPanel(
                contentRect: union,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false

            let view = WindowSelectionOverlayView(
                frame: CGRect(origin: .zero, size: union.size),
                candidates: candidates.map {
                    WindowCaptureCandidate(
                        id: $0.id,
                        frame: $0.frame.offsetBy(dx: -union.minX, dy: -union.minY),
                        title: $0.title,
                        applicationName: $0.applicationName,
                        layer: $0.layer
                    )
                }
            )
            view.onSelect = { [weak self] id in self?.finish(with: id) }
            view.onCancel = { [weak self] in self?.finish(with: CaptureError.cancelled) }
            panel.contentView = view
            self.panel = panel
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            view.window?.makeFirstResponder(view)
        }
    }

    private func finish(with id: UInt32) {
        guard let continuation else { return }
        self.continuation = nil
        panel?.orderOut(nil)
        panel = nil
        continuation.resume(returning: id)
    }

    private func finish(with error: Error) {
        guard let continuation else { return }
        self.continuation = nil
        panel?.orderOut(nil)
        panel = nil
        continuation.resume(throwing: error)
    }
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

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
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
