import AppKit
import Combine
import SwiftUI
import ClipForgeCore

@MainActor
final class BlurEditorToolbar: NSObject, NSToolbarDelegate {
    private let viewModel: BlurEditorViewModel
    private let tools = NSToolbarItem(itemIdentifier: .init("redaction.tools"))
    private let style = NSToolbarItem(itemIdentifier: .init("redaction.style"))
    private let popup = StylePopUpButton()
    private let parameters = NSToolbarItem(itemIdentifier: .init("redaction.parameters"))
    private var subscriptions = Set<AnyCancellable>()

    init(viewModel: BlurEditorViewModel) {
        self.viewModel = viewModel
        super.init()

        tools.label = "绘制工具"
        tools.view = NSHostingView(rootView: RedactionToolPicker(viewModel: viewModel))
        tools.autovalidates = false

        style.label = "遮蔽样式"
        popup.addItems(withTitles: BlurStyleKind.allCases.map(\.title))
        popup.setAccessibilityLabel(style.label)
        popup.toolTip = "选择遮蔽样式"
        popup.target = self
        popup.action = #selector(selectStyle)
        popup.wantsLayer = true
        popup.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
            owner: popup, userInfo: nil
        ))
        NotificationCenter.default.publisher(for: NSPopUpButton.willPopUpNotification, object: popup)
            .sink { [weak self] _ in self?.popup.animate(.open) }
            .store(in: &subscriptions)
        popup.sizeToFit()
        style.view = popup
        style.autovalidates = false

        parameters.label = "遮蔽参数"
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
            self?.popup.selectItem(withTitle: kind.title)
            self?.popup.animate(.selection)
        }.store(in: &subscriptions)
        viewModel.$isExporting.sink { [weak self] exporting in
            self?.tools.isEnabled = !exporting
            self?.popup.isEnabled = !exporting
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

    @objc private func selectStyle() {
        let index = popup.indexOfSelectedItem
        guard !viewModel.isExporting, BlurStyleKind.allCases.indices.contains(index) else { return }
        viewModel.selectStyleKind(BlurStyleKind.allCases[index])
    }
}

private final class StylePopUpButton: NSPopUpButton {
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
        .accessibilityLabel("绘制工具")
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
                    Picker("填充颜色", selection: Binding(
                        get: { viewModel.solidFill },
                        set: { viewModel.selectSolidFill($0) }
                    )) {
                        ForEach(SolidRedactionFill.allCases, id: \.self) { fill in
                            fill.symbol.tag(fill).help(fill.displayName)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .transition(parameterTransition)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "aqi.medium").accessibilityHidden(true)
                        Slider(
                            value: Binding(get: { viewModel.intensity }, set: { viewModel.updateIntensity($0) }),
                            in: 0.05...1.0,
                            onEditingChanged: { viewModel.handleIntensityEditingChanged($0) }
                        )
                        .accessibilityLabel("遮蔽强度")
                    }
                    .padding(.horizontal, 8)
                    .help("遮蔽强度")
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
                    .accessibilityLabel("画笔粗细")
                }
                .padding(.trailing, 8)
                .help("画笔粗细")
                .frame(width: 110)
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
        case .black: return "深黑遮蔽"
        case .white: return "纯白遮蔽"
        case .gray: return "浅灰遮蔽"
        case .autoBackground: return "自动吸取背景色"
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
