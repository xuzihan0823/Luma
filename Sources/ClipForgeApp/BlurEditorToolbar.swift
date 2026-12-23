import AppKit
import Combine
import SwiftUI
import ClipForgeCore

@MainActor
final class BlurEditorToolbar: NSObject, NSToolbarDelegate {
    private let viewModel: BlurEditorViewModel
    private let tools = NSToolbarItemGroup(
        itemIdentifier: .init("redaction.tools"),
        titles: BlurEditorTool.allCases.map(\.title),
        selectionMode: .selectOne, labels: nil, target: nil, action: nil
    )
    private let style = NSToolbarItem(itemIdentifier: .init("redaction.style"))
    private let popup = NSPopUpButton()
    private let parameters = NSToolbarItem(itemIdentifier: .init("redaction.parameters"))
    private var subscriptions = Set<AnyCancellable>()

    init(viewModel: BlurEditorViewModel) {
        self.viewModel = viewModel
        super.init()

        tools.label = "绘制工具"
        tools.controlRepresentation = .expanded
        tools.target = self
        tools.action = #selector(selectTool)
        tools.autovalidates = false

        style.label = "遮蔽样式"
        popup.addItems(withTitles: BlurStyleKind.allCases.map(\.title))
        popup.setAccessibilityLabel(style.label)
        popup.toolTip = "选择遮蔽样式"
        popup.target = self
        popup.action = #selector(selectStyle)
        popup.sizeToFit()
        style.view = popup
        style.autovalidates = false

        parameters.label = "遮蔽参数"
        parameters.view = NSHostingView(rootView: BlurEditorParameters(viewModel: viewModel))

        // Selection changes on the canvas and loading another image also update the toolbar.
        viewModel.$tool.sink { [weak self] tool in
            self?.tools.selectedIndex = BlurEditorTool.allCases.firstIndex(of: tool) ?? -1
        }.store(in: &subscriptions)
        viewModel.$styleKind.sink { [weak self] kind in
            self?.popup.selectItem(withTitle: kind.title)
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

    @objc private func selectTool() {
        let index = tools.selectedIndex
        guard !viewModel.isExporting, BlurEditorTool.allCases.indices.contains(index) else { return }
        viewModel.tool = BlurEditorTool.allCases[index]
    }

    @objc private func selectStyle() {
        let index = popup.indexOfSelectedItem
        guard !viewModel.isExporting, BlurStyleKind.allCases.indices.contains(index) else { return }
        viewModel.selectStyleKind(BlurStyleKind.allCases[index])
    }
}

private struct BlurEditorParameters: View {
    @ObservedObject var viewModel: BlurEditorViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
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
            .frame(maxWidth: .infinity)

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
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Keep the tool under the pointer while the two controls share the available space.
        .frame(width: 274, height: 36)
        .clipped()
        .disabled(viewModel.isExporting)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: viewModel.tool == .brush)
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
