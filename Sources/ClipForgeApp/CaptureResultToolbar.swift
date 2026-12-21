import AppKit
import ClipForgeCore

@MainActor
final class CaptureResultToolbarController: NSObject {
    private let pinWindowManager: PinWindowManager
    private let resultActions: ResultActions
    private var panel: NSPanel?
    private var asset: CaptureAsset?

    init(pinWindowManager: PinWindowManager, resultActions: ResultActions) {
        self.pinWindowManager = pinWindowManager
        self.resultActions = resultActions
    }

    func show(asset: CaptureAsset) {
        self.asset = asset
        let panel = makePanelIfNeeded()
        panel.title = "ClipForge · \(asset.mode.displayName)"
        panel.orderFrontRegardless()
    }

    @objc private func copyImage() {
        guard let asset else { return }
        resultActions.copyImage(asset: asset)
    }

    @objc private func save() {
        guard let asset else { return }
        resultActions.saveImage(asset: asset)
    }

    @objc private func pin() {
        guard let asset else { return }
        pinWindowManager.show(asset: asset)
    }

    @objc private func ocr() {
        guard let asset else { return }
        resultActions.recognizeText(asset: asset)
    }

    @objc private func close() {
        panel?.orderOut(nil)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 430, height: 58),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "ClipForge"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let stack = NSStackView(frame: CGRect(x: 12, y: 10, width: 406, height: 34))
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.distribution = .fillEqually
        stack.autoresizingMask = [.width, .height]
        stack.addArrangedSubview(NSButton(title: "复制", target: self, action: #selector(copyImage)))
        stack.addArrangedSubview(NSButton(title: "保存", target: self, action: #selector(save)))
        stack.addArrangedSubview(NSButton(title: "贴纸", target: self, action: #selector(pin)))
        stack.addArrangedSubview(NSButton(title: "OCR", target: self, action: #selector(ocr)))
        stack.addArrangedSubview(NSButton(title: "关闭", target: self, action: #selector(close)))
        panel.contentView = stack
        panel.center()
        self.panel = panel
        return panel
    }
}

private extension CaptureMode {
    var displayName: String {
        switch self {
        case .region: return "区域截图"
        case .display: return "全屏截图"
        case .window: return "窗口截图"
        case .longCapture: return "长截图"
        }
    }
}
