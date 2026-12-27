import AppKit
import SwiftUI

/// Borderless, keyable panel for the Spotlight-style history search palette.
/// Content draws its own Liquid Glass shapes over the transparent window.
final class SearchPaletteWindow: NSPanel {
    var handleKeyEvent: ((NSEvent) -> Bool)?

    init<Content: View>(size: CGSize, rootView: Content) {
        let rect = CGRect(origin: .zero, size: size)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = rect

        super.init(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        animationBehavior = .none
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        contentView = hostingView
        setContentSize(size)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if (event.type == .keyDown || event.type == .flagsChanged), handleKeyEvent?(event) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyEvent?(event) == true { return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, (event.charactersIgnoringModifiers?.lowercased() == "w" || event.keyCode == 13) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
