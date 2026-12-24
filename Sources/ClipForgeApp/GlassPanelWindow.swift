import AppKit
import SwiftUI

final class GlassPanelWindow: NSWindow {
    convenience init<Content: View>(title: String, initialSize: CGSize, resizable: Bool = false, rootView: Content) {
        let rect = CGRect(origin: .zero, size: initialSize)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = rect

        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if resizable { style.insert(.resizable) }
        self.init(
            contentRect: rect,
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        self.title = title
        installGlassContent(hostingView)

        setContentSize(initialSize)
        center()
    }

    var handleKeyEvent: ((NSEvent) -> Bool)?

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

extension NSWindow {
    func installGlassContent(_ content: NSView) {
        let rect = content.frame
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: rect)
            glassView.style = .regular
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = content
            contentView = glassView
        } else {
            let effectView = NSVisualEffectView(frame: rect)
            effectView.material = .hudWindow
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.autoresizingMask = [.width, .height]
            effectView.addSubview(content)
            contentView = effectView
        }
    }
}
