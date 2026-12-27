import LumaCore
import AppKit
import SwiftUI

/// The permission dialog may outlive the app process. Seeing it does not mean a capture succeeded.
struct FirstRunProgress {
    enum Status: String { case waitingForPermission, deferred, skipped, completed }
    private let defaults: UserDefaults
    private let key = "ClipForge.firstRunGuide.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var status: Status? { defaults.string(forKey: key).flatMap(Status.init) }

    func shouldStart(existingInstall: Bool, authorized: Bool) -> Bool {
        switch status {
        case nil: return !existingInstall
        case .waitingForPermission: return authorized
        case .completed, .skipped, .deferred: return false
        }
    }

    func mark(_ status: Status) {
        // Replaying the tour must never reset the original completion.
        guard self.status != .completed else { return }
        defaults.set(status.rawValue, forKey: key)
    }
}

/// Track AppKit coordinates of the actual SwiftUI control, including Form insets and scrolling.
struct SpotlightAnchor: NSViewRepresentable {
    var attach: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        attach(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

enum GuideStep: Equatable {
    case shortcuts, selecting, result, menu, translation
    case feature(title: String, number: Int, total: Int)
}

struct GuideCard: View {
    let step: GuideStep
    let message: String
    let next: () -> Void
    let translate: () -> Void
    let skip: () -> Void
    var previous: (() -> Void)? = nil

    private var labels: (String, String, String, String) {
        switch step {
        case .shortcuts: ("1 / 4", "command", L10n.text("选一个顺手的快捷键"), L10n.text("保存并试截"))
        case .selecting: ("2 / 4", "viewfinder", L10n.text("拖动鼠标，框选屏幕内容"), "")
        case .result: ("3 / 4", "checkmark.circle", L10n.text("第一张截图完成了"), L10n.text("下一步"))
        case .menu: ("4 / 4", "menubar.rectangle", L10n.text("从菜单栏找到 Luma"), L10n.text("完成"))
        case .translation: (L10n.text("可选"), "globe", L10n.text("选择翻译服务"), L10n.text("开始配置"))
        case let .feature(title, number, total):
            ("\(number) / \(total)", "lightbulb", title, number == total ? L10n.text("完成") : L10n.text("下一步"))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: labels.1).foregroundStyle(.tint)
                Text(labels.2).font(.system(size: 16, weight: .semibold))
                Spacer()
                Text(labels.0).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(message).font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(L10n.text("跳过引导"), action: skip).buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if let previous {
                    Button(L10n.text("上一步"), action: previous)
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                }
                if step == .result || step == .menu {
                    Button(L10n.text("设置翻译"), action: translate)
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                }
                Button(labels.3, action: next)
                    .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 372)
        .fixedSize(horizontal: false, vertical: true)
        // Keep the tour legible without taking keyboard focus from the target window.
        .environment(\.controlActiveState, .key)
    }
}

private final class GuidePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(level: NSWindow.Level) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .ignoresCycle]
    }
}

final class SpotlightMask: NSView {
    private let shade = CAShapeLayer()
    private let rim = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shade.fillRule = .evenOdd
        shade.fillColor = CGColor(gray: 0, alpha: 0.65)
        rim.fillColor = nil
        rim.lineWidth = 2
        rim.strokeColor = NSColor.systemBlue.cgColor
        rim.shadowColor = NSColor.systemBlue.cgColor
        rim.shadowRadius = 8
        rim.shadowOpacity = 0.85
        rim.shadowOffset = .zero
        layer?.addSublayer(shade)
        layer?.addSublayer(rim)
    }

    required init?(coder: NSCoder) { nil }

    func focus(_ rect: CGRect, animated: Bool) {
        let hole = CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addPath(hole)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (shape, target) in [(shade, path as CGPath), (rim, hole)] {
            shape.frame = bounds
            if animated, let previous = shape.presentation()?.path ?? shape.path {
                let transition = CABasicAnimation(keyPath: "path")
                transition.fromValue = previous
                transition.toValue = target
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                transition.duration = 0.28
                shape.add(transition, forKey: "focus")
            } else {
                shape.removeAnimation(forKey: "focus")
            }
            shape.path = target
        }
        CATransaction.commit()
    }
}

@MainActor
final class SpotlightGuide: NSObject {
    private(set) static weak var active: SpotlightGuide?
    private let backdrop = GuidePanel(level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1))
    private let bubble = GuidePanel(level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2))
    private let mask = SpotlightMask(frame: .zero)
    private var keyMonitor: Any?
    private var target: (() -> NSView?)?
    private var onExit: (() -> Void)?
    private var tracking: Timer?
    private var lastRect: CGRect = .null
    private var lastScreen: CGRect = .null

    override init() {
        super.init()
        backdrop.hasShadow = false
        backdrop.ignoresMouseEvents = true
        backdrop.contentView = mask
        bubble.hasShadow = true
        NotificationCenter.default.addObserver(self, selector: #selector(exitGuide),
            name: NSApplication.didResignActiveNotification, object: nil)
    }

    func show(_ step: GuideStep, target: @escaping () -> NSView?, message: String,
              next: @escaping () -> Void, translate: @escaping () -> Void = {}, skip: @escaping () -> Void,
              previous: (() -> Void)? = nil, interrupted: (() -> Void)? = nil) {
        if Self.active !== self { Self.active?.exitGuide() }
        Self.active = self
        self.target = target
        onExit = interrupted ?? skip
        // In the last step only, shade the menu bar too. Keep picker menus above the mask.
        let base = step == .menu ? NSWindow.Level.statusBar : .floating
        backdrop.level = NSWindow.Level(rawValue: base.rawValue + 1)
        bubble.level = NSWindow.Level(rawValue: base.rawValue + 2)
        let card = GuideCard(step: step, message: message, next: next, translate: translate, skip: skip,
                             previous: previous)
        let host = NSHostingView(rootView: card)
        let size = host.fittingSize
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: host.frame)
            glass.style = .regular
            glass.cornerRadius = 24
            glass.contentView = host
            bubble.contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: host.frame)
            effect.blendingMode = .behindWindow
            effect.material = .hudWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 24
            effect.layer?.masksToBounds = true
            effect.addSubview(host)
            bubble.contentView = effect
        }
        bubble.setContentSize(size)
        layoutSpotlight(transition: true)
        guard onExit != nil else { return }
        if keyMonitor == nil {
            var events: NSEvent.EventTypeMask = .keyDown
            if case .feature = step { events.formUnion([.leftMouseDown, .rightMouseDown]) }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    if event.type == .keyDown, event.keyCode == 53 {
                        if (event.window as? GlassPanelWindow)?.handleKeyEvent?(event) == true { return true }
                        skip()
                        return true
                    }
                    if case .feature = step, event.window !== self?.bubble {
                        skip()
                    }
                    return false
                }
                return consumed ? nil : event
            }
        }
        // A picker can scroll inside a Form without a window move or resize notification.
        if tracking == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutSpotlight(transition: false) }
            }
            RunLoop.main.add(timer, forMode: .common)
            tracking = timer
        }
    }

    @objc private func exitGuide() { onExit?() }

    func hide() {
        if Self.active === self { Self.active = nil }
        target = nil
        onExit = nil
        tracking?.invalidate()
        tracking = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        bubble.orderOut(nil)
        bubble.contentView = nil
        backdrop.orderOut(nil)
        lastRect = .null
        lastScreen = .null
    }

    static func targetFrame(_ view: NSView) -> CGRect? {
        guard let window = view.window, window.isVisible, !window.isMiniaturized,
              !view.isHiddenOrHasHiddenAncestor else { return nil }
        // Non-clipping AppKit hosts can report a visibleRect as large as the window.
        let visible = view.visibleRect.intersection(view.bounds)
        guard !visible.isEmpty else { return nil }
        return window.convertToScreen(view.convert(visible, to: nil))
    }

    private func layoutSpotlight(transition: Bool) {
        guard let view = target?(), let frame = Self.targetFrame(view), let screen = view.window?.screen else {
            exitGuide()
            return
        }
        let focus = frame.insetBy(dx: -6, dy: -5).intersection(screen.frame)
        guard !focus.isEmpty else { exitGuide(); return }
        guard transition || focus != lastRect || lastScreen != screen.frame else { return }
        let animate = transition && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let moving = animate && lastScreen == screen.frame
        lastScreen = screen.frame
        lastRect = focus
        backdrop.setFrame(screen.frame, display: false)
        mask.focus(focus.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY), animated: moving)
        let destination = Self.cardFrame(for: focus, size: bubble.frame.size, visible: screen.visibleFrame)
        if !moving { bubble.setFrame(destination, display: false) }
        if !backdrop.isVisible {
            backdrop.alphaValue = animate ? 0 : 1
            backdrop.orderFrontRegardless()
        }
        if transition {
            bubble.alphaValue = animate ? 0 : 1
            bubble.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animate ? 0.26 : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                backdrop.animator().alphaValue = 1
                bubble.animator().alphaValue = 1
                if moving { bubble.animator().setFrame(destination, display: true) }
            }
        }
    }

    static func cardFrame(for focus: CGRect, size: CGSize, visible: CGRect) -> CGRect {
        let area = visible.insetBy(dx: 14, dy: 14)
        let x = focus.midX - size.width / 2
        let y = focus.midY - size.height / 2
        let gap: CGFloat = 18
        let positions = [
            CGPoint(x: x, y: focus.minY - gap - size.height),
            CGPoint(x: x, y: focus.maxY + gap),
            CGPoint(x: focus.minX - gap - size.width, y: y),
            CGPoint(x: focus.maxX + gap, y: y)
        ]
        let frames = positions.map {
            CGRect(x: max(area.minX, min($0.x, area.maxX - size.width)),
                   y: max(area.minY, min($0.y, area.maxY - size.height)), width: size.width, height: size.height)
        }
        return frames.first { !$0.intersects(focus) } ?? frames[0]
    }
}
