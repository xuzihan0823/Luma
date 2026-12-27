import LumaCore
import AppKit
import SwiftUI

@MainActor
enum AppBundleLocator {
    static func draggableAppURL() -> URL {
        let currentBundle = Bundle.main.bundleURL
        if currentBundle.pathExtension.lowercased() == "app",
           FileManager.default.fileExists(atPath: currentBundle.path) {
            return currentBundle
        }

        let installedLuma = URL(fileURLWithPath: "/Applications/Luma.app")
        if FileManager.default.fileExists(atPath: installedLuma.path) {
            return installedLuma
        }

        let installedLegacy = URL(fileURLWithPath: "/Applications/ClipForge.app")
        if FileManager.default.fileExists(atPath: installedLegacy.path) {
            return installedLegacy
        }

        return currentBundle
    }

    static func appIcon(size: CGFloat = 64) -> NSImage {
        let icon: NSImage
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let bundledIcon = NSImage(contentsOf: icnsURL) {
            icon = bundledIcon
        } else if let appIcon = NSApp.applicationIconImage {
            icon = appIcon
        } else {
            icon = NSWorkspace.shared.icon(forFile: draggableAppURL().path)
        }
        let copy = icon.copy() as? NSImage ?? icon
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    static var appDisplayName: String {
        if let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !displayName.isEmpty {
            return displayName
        }
        if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String,
           !name.isEmpty {
            return name
        }
        return "Luma"
    }

    static var isRunningAsAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }
}

/// SwiftUI wrapper around an AppKit NSDraggingSource tile that writes a genuine `public.file-url`
/// drag item for Luma.app so macOS System Settings' Privacy table accepts the drop natively.
struct DraggableAppTile: NSViewRepresentable {
    let appURL: URL
    let appName: String
    let appIcon: NSImage
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragCompleted: ((Bool) -> Void)?

    func makeNSView(context: Context) -> DraggableAppTileView {
        let view = DraggableAppTileView(
            appURL: appURL,
            appName: appName,
            appIcon: appIcon
        )
        view.onDragStateChanged = onDragStateChanged
        view.onDragCompleted = onDragCompleted
        return view
    }

    func updateNSView(_ nsView: DraggableAppTileView, context: Context) {
        nsView.appURL = appURL
        nsView.appName = appName
        nsView.appIcon = appIcon
        nsView.onDragStateChanged = onDragStateChanged
        nsView.onDragCompleted = onDragCompleted
        nsView.refreshAppearance()
    }
}

final class DraggableAppTileView: NSView, NSDraggingSource {
    var appURL: URL
    var appName: String {
        didSet { titleLabel.stringValue = appName }
    }
    var appIcon: NSImage {
        didSet { iconView.image = appIcon }
    }
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragCompleted: ((Bool) -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: L10n.text("按住向上拖"))
    private let gripImageView = NSImageView()

    private var trackingAreaRef: NSTrackingArea?
    private var mouseDownPoint: NSPoint?
    private var didStartDragInCurrentPress = false
    private var isHovered = false
    private var isPressed = false

    init(appURL: URL, appName: String, appIcon: NSImage) {
        self.appURL = appURL
        self.appName = appName
        self.appIcon = appIcon
        super.init(frame: .zero)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1

        iconView.image = appIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = appName
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alphaValue = 0.72
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        if let gripImage = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            gripImageView.image = gripImage.withSymbolConfiguration(config)
        }
        gripImageView.contentTintColor = .tertiaryLabelColor
        gripImageView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(hintLabel)
        addSubview(gripImageView)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 30),
            iconView.heightAnchor.constraint(equalToConstant: 30),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -8),

            gripImageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            gripImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            gripImageView.widthAnchor.constraint(equalToConstant: 14),
            gripImageView.heightAnchor.constraint(equalToConstant: 14),

            hintLabel.trailingAnchor.constraint(equalTo: gripImageView.leadingAnchor, constant: -8),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L10n.text("拖动 \(appName) 到上方列表以允许屏幕录制"))
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let bgColor: NSColor
            let borderColor: NSColor

            if isPressed {
                bgColor = isDark
                    ? NSColor.white.withAlphaComponent(0.16)
                    : NSColor.white.withAlphaComponent(0.96)
                borderColor = Self.brandBlue.withAlphaComponent(0.65)
            } else if isHovered {
                bgColor = isDark
                    ? NSColor.white.withAlphaComponent(0.12)
                    : NSColor.white.withAlphaComponent(0.94)
                borderColor = Self.brandBlue.withAlphaComponent(0.45)
            } else {
                bgColor = isDark
                    ? NSColor.white.withAlphaComponent(0.08)
                    : NSColor.white.withAlphaComponent(0.84)
                borderColor = isDark
                    ? NSColor.white.withAlphaComponent(0.12)
                    : NSColor.black.withAlphaComponent(0.08)
            }

            layer?.backgroundColor = bgColor.cgColor
            layer?.borderColor = borderColor.cgColor
            hintLabel.alphaValue = isHovered || isPressed ? 0.95 : 0.68
            hintLabel.textColor = isHovered || isPressed ? Self.brandBlue : .secondaryLabelColor
            gripImageView.contentTintColor = isHovered || isPressed ? Self.brandBlue : .tertiaryLabelColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isPressed ? .closedHand : .openHand)
    }

    override func cursorUpdate(with event: NSEvent) {
        (isPressed ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
        NSCursor.openHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !didStartDragInCurrentPress {
            isPressed = false
        }
        refreshAppearance()
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDragInCurrentPress = false
        isPressed = true
        refreshAppearance()
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        isPressed = false
        didStartDragInCurrentPress = false
        refreshAppearance()
        if isHovered {
            NSCursor.openHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDragInCurrentPress else { return }
        let current = convert(event.locationInWindow, from: nil)
        if let origin = mouseDownPoint {
            let distance = hypot(current.x - origin.x, current.y - origin.y)
            guard distance >= 3 else { return }
        }

        didStartDragInCurrentPress = true
        onDragStateChanged?(true)

        let draggingItem = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let previewImage = makeDragPreviewImage()
        let dragSize = previewImage.size
        let dragFrame = NSRect(
            x: current.x - dragSize.width * 0.25,
            y: current.y - dragSize.height * 0.5,
            width: dragSize.width,
            height: dragSize.height
        )
        draggingItem.setDraggingFrame(dragFrame, contents: previewImage)

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .link, .generic]
        case .withinApplication:
            return [.copy, .generic]
        @unknown default:
            return [.copy]
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        isPressed = false
        didStartDragInCurrentPress = false
        mouseDownPoint = nil
        refreshAppearance()
        onDragStateChanged?(false)
        onDragCompleted?(!operation.isEmpty)
    }

    private static let brandBlue = NSColor(calibratedRed: 0.09, green: 0.48, blue: 0.98, alpha: 1.0)

    private func makeDragPreviewImage() -> NSImage {
        let size = NSSize(width: 196, height: 48)
        let icon = appIcon
        let name = appName
        return NSImage(size: size, flipped: false) { _ in
            let rect = NSRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)

            NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
            path.fill()

            Self.brandBlue.withAlphaComponent(0.45).setStroke()
            path.lineWidth = 1.25
            path.stroke()

            let iconRect = NSRect(x: 10, y: 9, width: 30, height: 30)
            icon.draw(in: iconRect)

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
            let text = name as NSString
            let textSize = text.size(withAttributes: attrs)
            text.draw(
                at: NSPoint(x: 48, y: (size.height - textSize.height) / 2),
                withAttributes: attrs
            )
            return true
        }
    }
}
