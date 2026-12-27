import AppKit
import Combine
import SwiftUI
import LumaCore

@MainActor
final class BlurEditorToolbar: NSObject, NSToolbarDelegate {
    private let viewModel: BlurEditorViewModel
    private let tools = NSToolbarItem(itemIdentifier: .init("redaction.tools"))
    private let style = NSToolbarItem(itemIdentifier: .init("redaction.style"))
    private let popup = StylePopUpButton()
    let stylePopover = NSPopover()
    private let parameters = NSToolbarItem(itemIdentifier: .init("redaction.parameters"))
    private var subscriptions = Set<AnyCancellable>()

    init(viewModel: BlurEditorViewModel) {
        self.viewModel = viewModel
        super.init()

        tools.label = L10n.text("绘制工具")
        let picker = NSHostingView(rootView: RedactionToolPicker(viewModel: viewModel))
        tools.view = picker
        viewModel.guide.attach(.tools, to: picker)
        tools.autovalidates = false

        style.label = L10n.text("遮蔽样式")
        popup.title = viewModel.styleKind.title
        popup.bezelStyle = .texturedRounded
        popup.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        popup.imagePosition = .imageTrailing
        stylePopover.behavior = .transient
        popup.setAccessibilityLabel(style.label)
        popup.toolTip = L10n.text("选择遮蔽样式")
        popup.target = self
        popup.action = #selector(toggleStyleMenu)
        popup.wantsLayer = true
        popup.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
            owner: popup, userInfo: nil
        ))
        popup.sizeToFit()
        style.view = popup
        viewModel.guide.attach(.style, to: popup)
        style.autovalidates = false

        parameters.label = L10n.text("遮蔽参数")
        let host = NSHostingView(rootView: BlurEditorParameters(viewModel: viewModel))
        host.sizingOptions = []
        let width = host.widthAnchor.constraint(equalToConstant: 160)
        NSLayoutConstraint.activate([width, host.heightAnchor.constraint(equalToConstant: 36)])
        parameters.view = host

        // Animate the toolbar item's actual width so AppKit resizes its glass along with the controls.
        viewModel.$tool.map { $0 == .brush }.removeDuplicates().sink { [weak host] brush in
            let target: CGFloat = brush ? 274 : 160
            guard host?.window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                width.constant = target
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.24
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                width.animator().constant = target
            }
        }.store(in: &subscriptions)

        // Selection changes on the canvas and loading another image also update the toolbar.
        viewModel.$styleKind.removeDuplicates().sink { [weak self] kind in
            self?.popup.title = kind.title
            self?.popup.setAccessibilityValue(kind.title)
            self?.popup.animate(.selection)
        }.store(in: &subscriptions)
        viewModel.$isExporting.sink { [weak self] exporting in
            self?.tools.isEnabled = !exporting
            self?.popup.isEnabled = !exporting
            if exporting { self?.stylePopover.close() }
        }.store(in: &subscriptions)
    }

    func install(on panel: NSPanel) {
        let toolbar = NSToolbar(identifier: "BlurEditorToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        panel.toolbarStyle = .unified
        panel.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, tools.itemIdentifier, style.itemIdentifier, parameters.itemIdentifier]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        [tools, style, parameters].first { $0.itemIdentifier == identifier }
    }

    @objc private func toggleStyleMenu() {
        guard !viewModel.isExporting, popup.window?.isVisible == true else { return }
        if stylePopover.isShown {
            stylePopover.close()
            return
        }

        popup.animate(.open)
        stylePopover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let list = BlurStyleList(viewModel: viewModel) { [weak self] kind in
            guard let self else { return }
            stylePopover.close()
            if let kind, !viewModel.isExporting { viewModel.selectStyleKind(kind) }
        }
        let host = NSHostingController(rootView: list)
        stylePopover.contentViewController = host
        stylePopover.contentSize = host.view.fittingSize
        stylePopover.show(relativeTo: popup.bounds, of: popup, preferredEdge: popup.isFlipped ? .maxY : .minY)
    }
}

struct BlurStyleList: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    let choose: (BlurStyleKind?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: BlurStyleKind?
    @State private var hovered: BlurStyleKind?
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 2) {
            ForEach(BlurStyleKind.allCases) { kind in
                let selected = kind == viewModel.styleKind
                let highlighted = kind == (hovered ?? focused)
                Button {
                    choose(kind)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(selected ? 1 : 0)
                            .accessibilityHidden(true)
                        Text(kind.title)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .foregroundStyle(highlighted ? Color.white : .primary)
                    .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .focusable()
                .focused($focused, equals: kind)
                .focusEffectDisabled()
                .onHover { inside in
                    if inside { hovered = kind }
                    else if hovered == kind { hovered = nil }
                }
            }
        }
        .padding(6)
        .frame(width: 144)
        .fixedSize()
        .onMoveCommand { direction in
            guard direction == .down || direction == .up else { return }
            let cases = BlurStyleKind.allCases
            let index = cases.firstIndex(of: hovered ?? focused ?? viewModel.styleKind) ?? 0
            hovered = nil
            focused = cases[(index + (direction == .down ? 1 : -1) + cases.count) % cases.count]
        }
        .onKeyPress(.return) {
            choose(hovered ?? focused ?? viewModel.styleKind)
            return .handled
        }
        .onExitCommand { choose(nil) }
        .opacity(expanded ? 1 : 0)
        .scaleEffect(expanded ? 1 : 0.93, anchor: .top)
        .offset(y: expanded ? 0 : -6)
        .onAppear {
            focused = viewModel.styleKind
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { expanded = true }
        }
    }
}

private final class StylePopUpButton: NSButton {
    enum Feedback { case hover, open, selection }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        animate(.hover)
    }

    func animate(_ feedback: Feedback) {
        guard isEnabled, window?.isVisible == true, let layer,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        let scales: [CGFloat]
        switch feedback {
        case .hover:
            guard layer.animation(forKey: "styleChange") == nil else { return }
            scales = [1, 1.05, 1.02, 1]
        case .open:
            scales = [1, 0.9, 0.96, 1]
        case .selection:
            scales = [1, 0.9, 1.04, 1]
        }

        // Scale around the button's center without moving its menu anchor or hit area.
        let bounce = CAKeyframeAnimation(keyPath: "transform")
        let x = layer.bounds.width * (0.5 - layer.anchorPoint.x)
        let y = layer.bounds.height * (0.5 - layer.anchorPoint.y)
        bounce.values = scales.map { scale in
            var transform = CATransform3DMakeScale(scale, scale, 1)
            transform.m41 = x * (1 - scale)
            transform.m42 = y * (1 - scale)
            return NSValue(caTransform3D: transform)
        }
        bounce.keyTimes = [0, 0.24, 0.64, 1]
        bounce.duration = feedback == .open ? 0.18 : 0.30
        bounce.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut), .init(name: .easeInEaseOut)]
        layer.add(bounce, forKey: "styleChange")

        layer.cornerRadius = layer.bounds.height / 2
        let glow = CAKeyframeAnimation(keyPath: "backgroundColor")
        let accent = NSColor.controlAccentColor
        glow.values = [0, feedback == .hover ? 0.13 : 0.23, 0].map { accent.withAlphaComponent($0).cgColor }
        glow.keyTimes = [0, 0.32, 1]
        glow.duration = bounce.duration + 0.04
        layer.add(glow, forKey: "styleHighlight")
    }
}

struct RedactionToolPicker: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    private let segmentWidth: CGFloat = 50

    var body: some View {
        let index = BlurEditorTool.allCases.firstIndex(of: viewModel.tool) ?? 0
        HStack(spacing: 0) {
            ForEach(BlurEditorTool.allCases) { tool in
                Button {
                    guard !viewModel.isExporting else { return }
                    viewModel.tool = tool
                } label: {
                    Text(tool.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(viewModel.tool == tool ? Color.white : Color.primary.opacity(0.78))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.17), value: viewModel.tool)
                        .frame(width: segmentWidth, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ToolPressStyle())
                .accessibilityAddTraits(viewModel.tool == tool ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            selection
                .frame(width: segmentWidth, height: 28)
                .keyframeAnimator(initialValue: CGFloat(1), trigger: viewModel.tool) { [reduceMotion] content, stretch in
                    content.scaleEffect(x: reduceMotion ? 1 : stretch, y: 1)
                } keyframes: { _ in
                    CubicKeyframe(1.16, duration: 0.10)
                    CubicKeyframe(0.97, duration: 0.12)
                    CubicKeyframe(1, duration: 0.08)
                }
                .offset(x: CGFloat(index) * segmentWidth * (direction == .rightToLeft ? -1 : 1))
                .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.18), value: viewModel.tool)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 4)
        .frame(height: 36)
        .disabled(viewModel.isExporting)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("绘制工具"))
    }

    @ViewBuilder private var selection: some View {
        if #available(macOS 26, *) {
            Capsule().fill(Color.accentColor).glassEffect(.regular.tint(.accentColor), in: .capsule)
        } else {
            Capsule().fill(Color.accentColor)
        }
    }
}

private struct ToolPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

private struct BlurEditorParameters: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                if viewModel.styleKind == .solid {
                    Picker(L10n.text("填充颜色"), selection: Binding(
                        get: { viewModel.solidFill },
                        set: { viewModel.selectSolidFill($0) }
                    )) {
                        ForEach(SolidRedactionFill.allCases, id: \.self) { fill in
                            fill.symbol.tag(fill).help(fill.displayName)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .guideTarget(.color, in: viewModel.guide)
                    .transition(parameterTransition)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "aqi.medium").accessibilityHidden(true)
                        Slider(
                            value: Binding(get: { viewModel.intensity }, set: { viewModel.updateIntensity($0) }),
                            in: 0.05...1.0,
                            onEditingChanged: { viewModel.handleIntensityEditingChanged($0) }
                        )
                        .accessibilityLabel(L10n.text("遮蔽强度"))
                    }
                    .padding(.horizontal, 8)
                    .help(L10n.text("遮蔽强度 · 向右增强打码效果，不影响智能识别"))
                    .guideTarget(.intensity, in: viewModel.guide)
                    .transition(parameterTransition)
                }
            }
            .frame(width: 160)

            if viewModel.tool == .brush {
                HStack(spacing: 6) {
                    Image(systemName: "scribble.variable").accessibilityHidden(true)
                    Slider(
                        value: Binding(get: { viewModel.brushWidth }, set: { viewModel.updateBrushWidth($0) }),
                        in: 0.008...0.08
                    )
                    .accessibilityLabel(L10n.text("画笔粗细"))
                }
                .padding(.trailing, 8)
                .help(L10n.text("画笔粗细"))
                .frame(width: 110)
                .guideTarget(.brushWidth, in: viewModel.guide)
                .transition(.opacity)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .disabled(viewModel.isExporting)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: viewModel.tool == .brush)
        .animation(reduceMotion ? .easeOut(duration: 0.1) : .easeInOut(duration: 0.18), value: viewModel.styleKind == .solid)
    }

    private var parameterTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity)
    }
}

private extension SolidRedactionFill {
    var displayName: String {
        switch self {
        case .black: return L10n.text("深黑遮蔽")
        case .white: return L10n.text("纯白遮蔽")
        case .gray: return L10n.text("浅灰遮蔽")
        case .autoBackground: return L10n.text("自动吸取背景色")
        }
    }

    var symbol: some View {
        let color: Color = switch self {
        case .black: Color(white: 0.10)
        case .white: .white
        case .gray: Color(white: 0.72)
        case .autoBackground: .primary
        }
        return Image(systemName: self == .autoBackground ? "eyedropper" : "circle.inset.filled")
            .symbolRenderingMode(.palette)
            .foregroundStyle(color, Color.secondary)
            .accessibilityLabel(displayName)
    }
}
