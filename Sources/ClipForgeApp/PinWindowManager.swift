import AppKit
import ClipForgeCore

@MainActor
final class PinWindowManager {
    private var windows: [UUID: NSPanel] = [:]

    func show(asset: CaptureAsset) {
        guard let fileURL = asset.fileURL, let image = NSImage(contentsOf: fileURL) else { return }
        let size = fittedSize(for: image.size, maxSide: 720)
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = CGSize(width: 160, height: 120)

        let closeButton = NSButton(title: "关闭", target: self, action: #selector(closeFocused))
        closeButton.bezelStyle = .texturedRounded
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        let imageView = NSImageView(frame: CGRect(origin: .zero, size: size))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView(frame: CGRect(origin: .zero, size: size))
        root.addSubview(imageView)
        root.addSubview(closeButton)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: root.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            closeButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 8)
        ])
        panel.contentView = root
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        windows[asset.id] = panel
    }

    func close(assetID: UUID) {
        windows.removeValue(forKey: assetID)?.close()
    }

    @objc private func closeFocused() {
        guard let window = NSApp.keyWindow,
              let assetID = windows.first(where: { $0.value === window })?.key else { return }
        close(assetID: assetID)
    }

    private func fittedSize(for original: CGSize, maxSide: CGFloat) -> CGSize {
        guard original.width > 0, original.height > 0 else {
            return CGSize(width: 360, height: 240)
        }
        let ratio = min(1, maxSide / max(original.width, original.height))
        return CGSize(width: max(160, original.width * ratio), height: max(120, original.height * ratio))
    }
}
