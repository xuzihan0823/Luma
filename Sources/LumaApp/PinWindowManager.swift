import AppKit
import LumaCore

@MainActor
final class PinWindowManager: NSObject, NSWindowDelegate {
    private let resultActions: ResultActions
    private let onBlur: ((CaptureAsset) -> Void)?
    private let loader = PinImageLoader()
    private var windows: [UUID: KeyablePinPanel] = [:]
    var activeAssetIDs: Set<UUID> { Set(windows.values.compactMap(\.assetID)) }

    init(resultActions: ResultActions, onBlur: ((CaptureAsset) -> Void)? = nil) {
        self.resultActions = resultActions
        self.onBlur = onBlur
        super.init()
    }

    func show(asset: CaptureAsset) {
        guard asset.fileURL != nil else {
            resultActions.showError(title: L10n.text("无法贴图"), message: L10n.text("截图不存在或无法读取。"))
            return
        }

        let logicalSize = PinWindowSizing.logicalImageSize(
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            scale: asset.scale,
            fallback: CGSize(width: 480, height: 320)
        )
        let screen = screenUnderMouse()
        let size = PinWindowSizing.fittedSize(
            logicalSize: logicalSize,
            visibleFrame: screen?.visibleFrame,
            margin: 16
        )
        guard size.width > 0, size.height > 0 else { return }

        let pinID = UUID()

        let panel = KeyablePinPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.pinID = pinID
        panel.assetID = asset.id
        panel.asset = asset
        panel.actionHandler = { [weak self, weak panel] action in
            guard let self, let panel, let currentAsset = panel.asset else { return }
            switch action {
            case .copy, .save:
                guard panel.exportTask == nil else { return }
                panel.exportTask = Task { [weak panel, resultActions = self.resultActions] in
                    if action == .copy {
                        await resultActions.copyImage(asset: currentAsset)
                    } else {
                        await resultActions.saveImage(asset: currentAsset)
                    }
                    if !Task.isCancelled { panel?.exportTask = nil }
                }
            case .ocr:
                self.resultActions.recognizeText(asset: currentAsset)
            case .translate:
                self.resultActions.translateImage(asset: currentAsset)
            case .blur:
                self.onBlur?(currentAsset)
            case .close:
                panel.close()
            }
        }
        panel.delegate = self
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentAspectRatio = size
        panel.minSize = PinWindowSizing.minimumWindowSize(for: size)

        let root = PinContentView(baseSize: size)
        root.actionHandler = { [weak panel] action in
            panel?.perform(action: action)
        }
        panel.contentView = root

        let visibleFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(origin: .zero, size: size)
        let existingFrames = windows.values.map(\.frame)
        let origin = PinWindowSizing.cascadedOrigin(
            size: size,
            visibleFrame: visibleFrame,
            existingFrames: existingFrames
        )
        panel.setFrame(CGRect(origin: origin, size: size), display: false)
        windows[pinID] = panel

        loadImage(for: panel)
    }

    private func loadImage(for panel: KeyablePinPanel, resizing: Bool = false) {
        guard let pinID = panel.pinID, windows[pinID] === panel, let asset = panel.asset,
              let request = PinImageLoader.Request(asset: asset, size: panel.frame.size,
                                                   scale: panel.backingScaleFactor),
              panel.request != request else { return }
        panel.loadTask?.cancel()
        panel.request = request
        panel.loadTask = Task { [weak self, weak panel, loader] in
            if resizing {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            let bitmap = await loader.load(request)
            guard !Task.isCancelled, let self, let panel, windows[pinID] === panel,
                  panel.request == request, let root = panel.contentView as? PinContentView else { return }
            panel.loadTask = nil
            guard let bitmap else {
                panel.request = nil
                if panel.bitmap == nil {
                    panel.close()
                    resultActions.showError(title: L10n.text("无法贴图"), message: L10n.text("截图不存在或无法读取。"))
                }
                return
            }
            panel.bitmap = bitmap
            // Let NSImageView scale the bounded representation. A logical-size
            // cache would allocate a second, unbounded image on large zooms.
            let image = NSImage(cgImage: bitmap, size: .zero)
            image.cacheMode = .never
            root.update(image: image)
            if !panel.isVisible {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
                panel.makeFirstResponder(root)
                root.guide.attach(.image, to: root)
                root.guide.showOnce()
            }
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let panel = notification.object as? KeyablePinPanel { loadImage(for: panel, resizing: true) }
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        if let panel = notification.object as? KeyablePinPanel { loadImage(for: panel, resizing: true) }
    }

    func close(assetID: UUID) {
        let matchingIDs = windows.compactMap { entry in
            entry.value.assetID == assetID ? entry.key : nil
        }
        for pinID in matchingIDs {
            windows.removeValue(forKey: pinID)?.close()
        }
    }

    func update(asset: CaptureAsset) {
        update(assetID: asset.id, with: asset)
    }

    func update(assetID: UUID, with asset: CaptureAsset) {
        guard asset.fileURL != nil else { return }
        for panel in windows.values where panel.assetID == assetID {
            panel.exportTask?.cancel()
            panel.exportTask = nil
            panel.assetID = asset.id
            panel.asset = asset
            // Never show the previous unredacted asset while a derivative loads.
            panel.bitmap = nil
            panel.request = nil
            (panel.contentView as? PinContentView)?.update(image: nil)
            loadImage(for: panel)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? KeyablePinPanel,
              let pinID = panel.pinID else { return }
        panel.exportTask?.cancel()
        panel.loadTask?.cancel()
        panel.bitmap = nil
        (panel.contentView as? PinContentView)?.update(image: nil)
        (panel.contentView as? PinContentView)?.guide.dismiss()
        if windows[pinID] === panel {
            windows.removeValue(forKey: pinID)
        }
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}

private enum PinAction {
    case copy
    case save
    case ocr
    case translate
    case blur
    case close
}

@MainActor
private final class KeyablePinPanel: NSPanel {
    var pinID: UUID?
    var assetID: UUID?
    var asset: CaptureAsset?
    var request: PinImageLoader.Request?
    var loadTask: Task<Void, Never>?
    var bitmap: CGImage?
    var exportTask: Task<Void, Never>?
    var actionHandler: ((PinAction) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func perform(action: PinAction) { actionHandler?(action) }

    override func cancelOperation(_ sender: Any?) {
        perform(action: .close)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let shortcut = shortcut(for: event) {
            handle(shortcut)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let shortcut = shortcut(for: event) {
            handle(shortcut)
        } else {
            super.keyDown(with: event)
        }
    }

    private func shortcut(for event: NSEvent) -> LumaShortcut? {
        let flags = event.modifierFlags
        return LumaShortcutMatcher.match(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            command: flags.contains(.command),
            option: flags.contains(.option),
            control: flags.contains(.control),
            shift: flags.contains(.shift)
        )
    }

    private func handle(_ shortcut: LumaShortcut) {
        switch shortcut {
        case .copy: perform(action: .copy)
        case .save: perform(action: .save)
        case .ocr: perform(action: .ocr)
        case .translate: perform(action: .translate)
        case .blur: perform(action: .blur)
        case .close: perform(action: .close)
        case .pin: break
        }
    }
}

@MainActor
private final class FirstMouseCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class PinContentView: NSView {
    let guide = FeatureGuide(.pin)
    private let baseSize: CGSize
    private let imageView: NSImageView
    private let closeButton: FirstMouseCloseButton
    var actionHandler: ((PinAction) -> Void)?

    init(baseSize: CGSize) {
        self.baseSize = baseSize
        imageView = NSImageView(frame: CGRect(origin: .zero, size: baseSize))
        closeButton = FirstMouseCloseButton(frame: CGRect(x: max(4, baseSize.width - 30), y: max(4, baseSize.height - 30), width: 22, height: 22))
        super.init(frame: CGRect(origin: .zero, size: baseSize))

        wantsLayer = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)

        closeButton.title = ""
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.text("关闭"))
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.bezelStyle = .regularSquare
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.72).cgColor
        closeButton.layer?.cornerRadius = 11
        closeButton.alphaValue = 0
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        addSubview(closeButton)

        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    func update(image: NSImage?) {
        imageView.image = image
        needsDisplay = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let buttonSize: CGFloat = 22
        let inset: CGFloat = 8
        closeButton.frame = CGRect(
            x: max(4, bounds.width - buttonSize - inset),
            y: max(4, bounds.height - buttonSize - inset),
            width: buttonSize,
            height: buttonSize
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if closeButton.frame.contains(point) { return closeButton }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let window, event.momentumPhase.isEmpty else { return }
        let rawDelta = event.scrollingDeltaY
        guard rawDelta != 0 else { return }
        let upDelta = event.isDirectionInvertedFromDevice ? -rawDelta : rawDelta
        let factor = PinWindowSizing.scrollZoomFactor(
            deltaY: upDelta,
            isPrecise: event.hasPreciseScrollingDeltas
        )
        applyZoom(scaleFactor: factor, in: window)
    }

    override func magnify(with event: NSEvent) {
        guard let window, event.magnification != 0 else { return }
        applyZoom(scaleFactor: max(0.2, 1 + event.magnification), in: window)
    }

    override func cancelOperation(_ sender: Any?) {
        actionHandler?(.close)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            actionHandler?(.close)
        } else {
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: L10n.text("复制"), action: #selector(copyPressed), keyEquivalent: "c")
        menu.addItem(withTitle: L10n.text("保存位置…"), action: #selector(savePressed), keyEquivalent: "s")
        menu.addItem(withTitle: L10n.text("提取文字"), action: #selector(ocrPressed), keyEquivalent: "o")
        menu.addItem(withTitle: L10n.text("翻译"), action: #selector(translatePressed), keyEquivalent: "t")
        menu.addItem(withTitle: L10n.text("模糊"), action: #selector(blurPressed), keyEquivalent: "b")
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.text("关闭"), action: #selector(closePressed), keyEquivalent: "")
        menu.items.forEach { item in
            item.target = self
            item.keyEquivalentModifierMask = [.command]
        }
        let help = menu.insertItem(withTitle: L10n.text("重看贴图引导"), action: #selector(FeatureGuide.replay), keyEquivalent: "", at: menu.items.count - 1)
        help.target = guide
        return menu
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            closeButton.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            closeButton.animator().alphaValue = 0
        }
    }

    private func applyZoom(scaleFactor: CGFloat, in window: NSWindow) {
        let newFrame = PinWindowSizing.zoomedFrame(
            currentFrame: window.frame,
            baseSize: baseSize,
            scaleFactor: scaleFactor,
            anchorInScreen: NSEvent.mouseLocation
        )
        window.setFrame(newFrame, display: true)
    }

    @objc private func copyPressed() { actionHandler?(.copy) }
    @objc private func savePressed() { actionHandler?(.save) }
    @objc private func ocrPressed() { actionHandler?(.ocr) }
    @objc private func translatePressed() { actionHandler?(.translate) }
    @objc private func blurPressed() { actionHandler?(.blur) }
    @objc private func closePressed() { actionHandler?(.close) }
}
