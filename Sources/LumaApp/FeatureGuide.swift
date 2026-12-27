import LumaCore
import AppKit
import SwiftUI

enum GuideFeature: String, CaseIterable {
    case preview, redaction, history, longCapture, pin, ocr, translation, settings

    enum Target {
        case actions, tools, recognition, style, intensity, color, brushWidth, undo, compare, zoom
        case list, empty, header, image, source, provider, general, hotKeys, recording, translation
    }

    struct Page {
        let target: Target
        let title: String
        let message: String

        init(_ target: Target, _ title: String, _ message: String) {
            self.target = target
            self.title = title
            self.message = message
        }
    }

    var pages: [Page] {
        switch self {
        case .preview:
            [
                Page(.actions, L10n.text("处理这张截图"), L10n.text("点「模糊」遮住敏感内容，或点「贴图」让截图浮在其他窗口上方。⌘C 复制，⌘S 另存为图片。")),
                Page(.source, L10n.text("提取文字或翻译"), L10n.text("「提取文字」可先校对再复制。「翻译」会直接用已配置的服务翻译截图文字。"))
            ]
        case .redaction:
            [
                Page(.tools, L10n.text("选择打码工具"), L10n.text("「智能」可以点选识别框，也能在空白处拖出矩形。「框选」适合整块区域，「画笔」适合不规则边缘，选中后可用右侧滑块调粗细。")),
                Page(.recognition, L10n.text("确认要遮住的内容"), L10n.text("识别框只是提示。用「智能」单击框内内容打码，再点一次取消。隐藏识别框不会移除已加的遮蔽。")),
                Page(.style, L10n.text("选择遮蔽样式"), L10n.text("点这里切换马赛克、高斯模糊、毛玻璃或纯色。要完全遮住账号等敏感信息，可选不透明的纯色。")),
                Page(.intensity, L10n.text("调节遮蔽强度"), L10n.text("往右拖，马赛克方块更大，模糊或毛玻璃效果更强。它不影响识别灵敏度。选中遮蔽时只调整该处，未选中时用于下一次打码。")),
                Page(.color, L10n.text("选择填充颜色"), L10n.text("纯色模式用颜色代替强度滑块。选择颜色即可更改选中的遮蔽，或用于下一次打码。")),
                Page(.brushWidth, L10n.text("调整画笔粗细"), L10n.text("右侧滑块控制接下来画出的笔画宽度，往右拖会变粗。左侧仍用于设置遮蔽效果。")),
                Page(.undo, L10n.text("修改已画的遮蔽"), L10n.text("从左到右可以撤销、重做或清空遮蔽。也可以按 ⌘Z 撤销，按 ⇧⌘Z 重做。")),
                Page(.compare, L10n.text("按住对比原图"), L10n.text("按住「原图」或空格键可临时查看未打码的内容，松开恢复。请留意周围是否有人能看到屏幕。")),
                Page(.zoom, L10n.text("放大检查细节"), L10n.text("用减号和加号缩放画面，点中间的比例或按 ⌘0 让图片适应窗口。")),
                Page(.actions, L10n.text("导出打码结果"), L10n.text("复制或保存会导出打码后的图片。「完成」会把结果加入历史并返回预览，历史中仍可能保留原图。"))
            ]
        case .history:
            [
                Page(.empty, L10n.text("在这里找回截图"), L10n.text("截图后，选中缩略图即可预览。按 ⌘C 复制，⌘S 另存。保留时间可在「设置 → 通用」里调整。")),
                Page(.list, L10n.text("选择与删除截图"), L10n.text("按住 ⌘ 或 ⇧ 可多选。按 ⌘⌫ 删除所选截图，或选择清空历史。确认后会跳过其他窗口正在使用的截图。")),
                Page(.actions, L10n.text("使用选中的截图"), L10n.text("选中一张截图后，可提取文字、翻译、贴图或打码。按 ⌘C 复制，⌘S 另存为原分辨率 PNG。"))
            ]
        case .longCapture:
            [
                Page(.header, L10n.text("选择滚动方向"), L10n.text("开始滚动前，点箭头切换横向或纵向。右侧可以暂停、继续，或用回转箭头放弃已拼接部分，从当前画面重新开始。")),
                Page(.image, L10n.text("手动滚动，查看拼接"), L10n.text("在选区内缓慢滚动，Luma 会自动拼接。若提示匹配失败，慢慢滚回上一处，再继续滚动。")),
                Page(.actions, L10n.text("完成长截图"), L10n.text("点下方任意操作结束拼接并处理长图。可以贴图、复制、保存、提取文字或翻译。右上角的关闭按钮会取消截图。"))
            ]
        case .pin:
            [
                Page(.image, L10n.text("拖动与缩放贴图"), L10n.text("拖动图片改变位置，滚动鼠标或双指捏合缩放。右键可复制、保存、提取文字、翻译、打码或重看引导。退出引导后按 Esc 关闭贴图。"))
            ]
        case .ocr:
            [
                Page(.source, L10n.text("校对识别文字"), L10n.text("文字在本机识别。「原始排版」保留识别行，「智能排版」整理段落和表格。两种排版可以分别编辑，切换时保留修改。")),
                Page(.actions, L10n.text("复制校对后的文字"), L10n.text("点「复制全文」或按 ⌘↩，复制当前排版下编辑好的文字。"))
            ]
        case .translation:
            [
                Page(.source, L10n.text("检查翻译原文"), L10n.text("可编辑原文后重新翻译。顶部可切换双语对照。原文未改动且译文能对齐时，还可在原图上查看。")),
                Page(.provider, L10n.text("确认翻译服务"), L10n.text("左上角可切换本次翻译的服务和模型，默认值在「翻译设置」中修改。切换后点「翻译」才会将原文发送给所选服务。")),
                Page(.actions, L10n.text("选择目标语言"), L10n.text("点「翻译」或按 ⌘↩ 开始或停止。长文自动分段，全部完成后可复制译文。"))
            ]
        case .settings:
            [
                Page(.general, L10n.text("语言与截图设置"), L10n.text("在这里切换界面语言、设置另存截图的默认文件夹，或调整新截图的保留时间。")),
                Page(.hotKeys, L10n.text("设置全局快捷键"), L10n.text("点「录入」后按下组合键，按 Esc 可取消。也可以从列表选择预设。每个截图方式需使用不同的组合，保存后立即生效。")),
                Page(.translation, L10n.text("配置翻译服务"), L10n.text("在这里选择服务和语言。使用第三方服务时可先「测试翻译」，确认连接正常后再保存。"))
            ]
        }
    }
}

/// Each window owns its anchors and shares one spotlight with other feature tours.
@MainActor
final class FeatureGuide: NSObject {
    static var automaticDefaults: UserDefaults?
    private static let spotlight = SpotlightGuide()
    private(set) static var current: FeatureGuide?
    private let feature: GuideFeature
    private let defaults: UserDefaults?
    private var targets: [GuideFeature.Target: () -> NSView?] = [:]
    private var pages: [GuideFeature.Page] = []
    private var startedAt = ContinuousClock.now
    private(set) var index = 0
    private var key: String { "ClipForge.featureGuide.v1.\(feature.rawValue)" }

    init(_ feature: GuideFeature, defaults: UserDefaults? = FeatureGuide.automaticDefaults) {
        self.feature = feature
        self.defaults = defaults
    }

    func attach(_ target: GuideFeature.Target, to view: NSView) {
        targets[target] = { [weak view] in view }
    }

    var availablePages: [GuideFeature.Page] {
        feature.pages.filter { page in
            guard let view = targets[page.target]?() else { return false }
            return SpotlightGuide.targetFrame(view) != nil
        }
    }

    func showOnce() {
        guard let defaults, !defaults.bool(forKey: key),
              SpotlightGuide.active == nil else { return }
        present()
    }

    func markShown() { defaults?.set(true, forKey: key) }

    @objc func replay() {
        if present() { markShown() }
    }

    @discardableResult
    private func present() -> Bool {
        let available = availablePages
        guard !available.isEmpty else { return false }
        Self.current?.dismiss()
        Self.current = self
        startedAt = .now
        pages = available
        move(to: 0)
        return Self.current === self
    }

    func move(to index: Int) {
        guard Self.current === self else { return }
        guard pages.indices.contains(index) else { dismiss(); return }
        self.index = index
        if index > 0 { markShown() }
        let page = pages[index]
        let step = GuideStep.feature(title: page.title, number: index + 1, total: pages.count)
        Self.spotlight.show(step, target: { [weak self] in self?.targets[page.target]?() },
            message: page.message,
            next: { [weak self] in self?.move(to: index + 1) },
            skip: { [weak self] in self?.dismiss() },
            previous: index == 0 ? nil : { [weak self] in self?.move(to: index - 1) },
            interrupted: { [weak self] in self?.dismiss(interrupted: true) })
    }

    func dismiss(interrupted: Bool = false) {
        guard Self.current === self else { return }
        // A focus handoff can deactivate the app before the first card becomes readable.
        if !interrupted || startedAt.duration(to: .now) >= .seconds(1) { markShown() }
        Self.spotlight.hide()
        Self.current = nil
        pages = []
    }

    func helpButton() -> NSButton {
        let button = NSButton(title: "", target: self, action: #selector(replay))
        button.bezelStyle = .helpButton
        button.toolTip = L10n.text("重看使用引导")
        button.setAccessibilityLabel(L10n.text("重看使用引导"))
        return button
    }
}

extension View {
    func guideTarget(_ target: GuideFeature.Target, in guide: FeatureGuide) -> some View {
        background(SpotlightAnchor { [weak guide] in guide?.attach(target, to: $0) }.allowsHitTesting(false))
    }
}

struct FeatureGuideButton: View {
    let guide: FeatureGuide

    var body: some View {
        Button(action: guide.replay) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("重看使用引导"))
        .help(L10n.text("重看使用引导"))
    }
}
