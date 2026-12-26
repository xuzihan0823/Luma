import AppKit
import CoreGraphics
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import ClipForgeApp
@testable import ClipForgeCore

@Test("Tool hints resize on one line and return to their original width")
@MainActor func redactionHintLayout() {
    struct Hint: View {
        let tool: BlurEditorTool
        @Namespace private var namespace

        var body: some View {
            BlurEditorToolHint(tool: tool, namespace: namespace)
        }
    }

    _ = NSApplication.shared
    let host = NSHostingView(rootView: Hint(tool: .smart))
    let original = host.fittingSize
    #expect(original.height == 26)
    for tool in [BlurEditorTool.brush, .rectangle, .smart] {
        host.rootView = Hint(tool: tool)
        let size = host.fittingSize
        #expect(size.height == original.height)
        #expect(size.width > 0)
        if tool == .smart {
            #expect(size == original)
        } else {
            #expect(size.width < original.width)
        }
    }
}

@Test("Redaction toolbar expands only for the brush and locks during export")
@MainActor func redactionMenuLayout() throws {
    _ = NSApplication.shared
    let model = BlurEditorViewModel()
    let controller = BlurEditorToolbar(viewModel: model)
    let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 840, height: 540),
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false
    )
    panel.title = "智能模糊"
    panel.isReleasedWhenClosed = false
    defer { panel.close() }
    controller.install(on: panel)
    panel.subtitle = "3840 × 2160"
    panel.layoutIfNeeded()
    let toolbar = try #require(panel.toolbar)
    let group = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "redaction.tools" })
    let picker = try #require(group.view as? NSHostingView<RedactionToolPicker>)
    let popup = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "redaction.style" }?.view as? NSButton)
    let parameters = try #require(toolbar.items.last?.view)
    #expect(picker.fittingSize.height == 36)
    let pickerWidth = picker.fittingSize.width

    for tool in BlurEditorTool.allCases {
        model.tool = tool
        #expect(picker.fittingSize.width == pickerWidth)
        for style in BlurStyleKind.allCases {
            model.styleKind = style
            panel.layoutIfNeeded()
            #expect(popup.title == style.title)
            #expect(parameters.fittingSize == NSSize(width: tool == .brush ? 274 : 160, height: 36))
            #expect(toolbar.visibleItems?.count == toolbar.items.count)
        }
    }

    func tap(_ tool: BlurEditorTool) throws {
        let index = try #require(BlurEditorTool.allCases.firstIndex(of: tool))
        let x = picker.bounds.width * (CGFloat(index) + 0.5) / CGFloat(BlurEditorTool.allCases.count)
        let location = picker.convert(NSPoint(x: x, y: picker.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            panel.sendEvent(event)
        }
    }

    // AppKit only dispatches toolbar clicks to a window that has been ordered in.
    panel.alphaValue = 0
    panel.hidesOnDeactivate = false
    panel.orderFrontRegardless()
    panel.layoutIfNeeded()
    for tool in [BlurEditorTool.smart, .brush, .rectangle] {
        try tap(tool)
        #expect(model.tool == tool)
    }
    let hover = try #require(NSEvent.enterExitEvent(
        with: .mouseEntered, location: popup.convert(NSPoint(x: popup.bounds.midX, y: popup.bounds.midY), to: nil),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
        context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
    ))
    let motionEnabled = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let selectedStyle = popup.title
    popup.mouseEntered(with: hover)
    #expect((popup.layer?.animation(forKey: "styleHighlight") != nil) == motionEnabled)
    popup.layer?.removeAnimation(forKey: "styleChange")
    #expect(popup.sendAction(popup.action, to: popup.target))
    #expect(controller.stylePopover.isShown)
    #expect(controller.stylePopover.animates == motionEnabled)
    #expect(controller.stylePopover.behavior == .transient)
    let list = try #require(controller.stylePopover.contentViewController as? NSHostingController<BlurStyleList>)
    #expect(list.rootView.viewModel === model)
    #expect(controller.stylePopover.contentSize == list.view.fittingSize)
    #expect(controller.stylePopover.positioningRect == popup.bounds)
    #expect((popup.layer?.animation(forKey: "styleChange") != nil) == motionEnabled)
    #expect(popup.title == selectedStyle)

    model.isExporting = true
    #expect(!group.isEnabled && !popup.isEnabled)
    list.rootView.choose(.pixelate)
    #expect(popup.title == selectedStyle)
    try tap(.brush)
    #expect(model.tool == .rectangle)
    model.isExporting = false
    #expect(group.isEnabled && popup.isEnabled)
    withExtendedLifetime(controller) {}
}

@Test("The preview retains color and fits a Retina card without resizing the original PNG")
func retinaPreviewSize() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
    defer { try? FileManager.default.removeItem(at: url) }
    let image = try makeSolidImage(width: 1280, height: 720, r: 210, g: 30, b: 60)
    let output = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(output, image, nil)
    try #require(CGImageDestinationFinalize(output))
    let loaded = await ResultPreviewLoader().load(url, backingScale: 2)
    let preview = try #require(loaded)
    #expect(preview.width == 1120 && preview.height == 630)
    let pixel = try sampleRGBA(preview, x: 500, y: 300)
    #expect(pixel.0 == 210 && pixel.1 == 30 && pixel.2 == 60)
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    #expect(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width == 1280)
}

@Test("Result preview closes after the copy shortcut writes PNG data")
@MainActor func resultPreviewDismissesAfterCopy() async throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("luma-result-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let image = try makeSolidImage(width: 20, height: 20, r: 10, g: 20, b: 30)
    let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    let url = directory.appendingPathComponent("shot.png")
    try data.write(to: url)

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let actions = ResultActions(imagePasteboard: board)
    let controller = CaptureResultToolbarController(
        pinWindowManager: PinWindowManager(resultActions: actions),
        resultActions: actions
    )
    controller.show(asset: CaptureAsset(mode: .region, pixelWidth: 20, pixelHeight: 20, scale: 1, fileURL: url))
    let panel = try #require(controller.previewWindow)
    defer { panel.orderOut(nil) }
    #expect(controller.activeAssetID != nil)

    let event = try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "c",
        charactersIgnoringModifiers: "c",
        isARepeat: false,
        keyCode: 8
    ))
    #expect(panel.performKeyEquivalent(with: event))
    await controller.exportTask?.value
    #expect(board.data(forType: .png) == data)
    #expect(controller.previewWindow == nil)
    #expect(controller.activeAssetID == nil)
}

@Test("Window positions are flipped once around the primary screen, including vertically stacked displays")
func windowCoordinates() {
    for (screenY, appKitY) in [(20, 780), (-500, 1300), (1080, -280)] {
        let frame = CGRect(x: -480, y: screenY, width: 400, height: 280)
        let window = WindowCaptureCandidate(id: 10, frame: frame, title: "", applicationName: "", layer: 0)
        #expect(window.appKitFrame(primaryMaxY: 1080) == CGRect(x: -480, y: appKitY, width: 400, height: 280))
        let upperLeft = CGRect(x: -1280, y: 1080, width: 1280, height: 720)
        let local = window.localized(to: upperLeft, primaryMaxY: 1080)
        if screenY == -500 {
            #expect(local?.frame == CGRect(x: 800, y: 220, width: 400, height: 280))
        } else {
            #expect(local == nil)
        }
    }
}

@Test("A conflicting key neither disables other commands nor discards previous working bindings")
@MainActor func hotKeyConflicts() {
    var active = Set<HotKeyOption>()
    var busy: Set<HotKeyOption> = [.commandShift4]
    var attempts = 0
    let manager = GlobalHotKeyManager { option, _ in
        attempts += 1
        guard !busy.contains(option), active.insert(option).inserted else { return nil }
        return { active.remove(option) }
    }
    var saved = HotKeyPreferences.defaults
    saved.window = .commandShift4
    manager.registerDefaults(saved)
    #expect(manager.unavailable == [.window])
    #expect(active == [.commandControl2, .commandControl3, .commandControl5, .commandControl6])
    #expect(manager.apply(.defaults))
    #expect(manager.unavailable.isEmpty)
    #expect(active.count == 5)
    let before = attempts
    var swap = HotKeyPreferences.defaults
    swap.region = .commandControl3
    swap.display = .commandControl2
    #expect(manager.apply(swap))
    #expect(attempts == before)
    busy.insert(.commandOption3)
    var changed = swap
    changed.region = .commandOption2
    changed.display = .commandOption3
    #expect(!manager.apply(changed))
    #expect(manager.preferences == swap)
    #expect(active == [.commandControl2, .commandControl3, .commandControl4, .commandControl5, .commandControl6])
    manager.stop()
    #expect(active.isEmpty)
}

private func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        bytes[i] = r
        bytes[i + 1] = g
        bytes[i + 2] = b
        bytes[i + 3] = a
    }
    let data = Data(bytes)
    let provider = try #require(CGDataProvider(data: data as CFData))
    return try #require(CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ))
}

private func sampleRGBA(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try #require(CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Draw image shifted so (x, y) in top-left CGImage coordinates lands on pixel (0, 0)
    let drawY = -(image.height - 1 - y)
    context.draw(image, in: CGRect(x: -x, y: drawY, width: image.width, height: image.height))
    return (pixel[0], pixel[1], pixel[2], pixel[3])
}

@Test("Independent windows use native dimensions without shadows, cursor or desktop clipping")
func windowConfiguration() throws {
    let config = try ScreenCaptureProvider.windowConfiguration(size: CGSize(width: 480.5, height: 300), scale: 2)
    #expect(config.width == 961 && config.height == 600)
    #expect(config.ignoreShadowsSingleWindow && config.ignoreGlobalClipSingleWindow)
    #expect(!config.showsCursor && !config.capturesAudio)
    if #available(macOS 14.2, *) { #expect(!config.includeChildWindows) }
    #expect(throws: CaptureError.self) {
        try ScreenCaptureProvider.windowConfiguration(size: .zero, scale: 1)
    }
    #expect(throws: CaptureError.self) {
        try ScreenCaptureProvider.windowConfiguration(size: CGSize(width: 20_000, height: 20_000), scale: 1)
    }
}

@Test("A covering red panel is absent from the selected blue window",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_WINDOW_TEST"] == "1"))
@MainActor func captureCoveredWindow() async throws {
    guard #available(macOS 14.4, *) else { return }
    _ = NSApplication.shared
    func panel(_ rect: CGRect, color: NSColor) -> NSPanel {
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.animationBehavior = .none
        panel.backgroundColor = color
        panel.hasShadow = false
        panel.orderFrontRegardless()
        panel.display()
        return panel
    }
    let frame = CGRect(x: 80, y: 80, width: 160, height: 120)
    let target = panel(frame, color: .blue)
    let cover = panel(frame.insetBy(dx: 30, dy: 30), color: .red)
    defer { cover.close(); target.close() }
    try await checkWindowPixels(targetID: UInt32(target.windowNumber), coverID: UInt32(cover.windowNumber), frame: frame)
}

@available(macOS 14.4, *)
private func checkWindowPixels(targetID: UInt32, coverID: UInt32, frame: CGRect) async throws {
    // WindowServer can report zero-size or animated frames while other
    // AppKit tests are ordering panels. Wait for both real surfaces.
    let deadline = ContinuousClock.now + .seconds(4)
    var selectedWindow: SCWindow?
    repeat {
        let windows = try await SCShareableContent.currentProcess.windows
        if let selected = windows.first(where: { $0.windowID == targetID && $0.isOnScreen }),
           selected.frame.size == frame.size,
           let cover = windows.first(where: { $0.windowID == coverID && $0.isOnScreen }),
           cover.frame.contains(CGPoint(x: selected.frame.midX, y: selected.frame.midY)) {
            selectedWindow = selected
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < deadline
    let selected = try #require(selectedWindow)
    let (image, scale) = try await ScreenCaptureProvider.captureWindow(selected)
    #expect(image.width == Int(frame.width * scale) && image.height == Int(frame.height * scale))
    let center = try sampleRGBA(image, x: image.width / 2, y: image.height / 2)
    #expect(center.2 > 180 && center.0 < 80)
}

private actor MockFilterLoaderState {
    var loadCount = 0
    var version = 0
    var operationAttempts = 0
    var gate: CheckedContinuation<Void, Never>?

    func recordAttempt() {
        operationAttempts += 1
    }

    func nextEntries(holdFirstLoad: Bool = false) async throws -> [CGDirectDisplayID: DisplayFilterEntry<String>] {
        loadCount += 1
        let currentLoad = loadCount
        if holdFirstLoad, currentLoad == 1 {
            await withCheckedContinuation { continuation in
                gate = continuation
            }
        }
        version += 1
        let tag = "filter-v\(version)"
        return [
            1: DisplayFilterEntry(displayID: 1, filter: tag, pointSize: CGSize(width: 1440, height: 900))
        ]
    }

    func releaseGate() {
        gate?.resume()
        gate = nil
    }
}

private struct TransientCaptureFailure: Error {}

@Test("DisplayFilterCache caches entries, invalidates cleanly, retries transient failures, and skips retry on permissionDenied")
func displayFilterCacheBehavior() async throws {
    let state = MockFilterLoaderState()
    let cache = DisplayFilterCache<String> {
        try await state.nextEntries()
    }

    await cache.warmUp()
    let first = try #require(await cache.entry(for: 1))
    let second = try #require(await cache.entry(for: 1))
    #expect(first.filter == "filter-v1")
    #expect(second.filter == "filter-v1")
    #expect(await state.loadCount == 1)

    // Cached entry fails transiently -> invalidates, refreshes, and succeeds on retry
    let recovered: String = try await cache.withRetry(
        displayID: 1,
        shouldRetry: ScreenCaptureProvider.shouldRetryDisplayCapture(after:)
    ) { entry in
        if entry.filter == "filter-v1" {
            throw TransientCaptureFailure()
        }
        return entry.filter
    }
    #expect(recovered == "filter-v2")
    #expect(await state.loadCount == 2)

    // Permission denied must NOT trigger a retry
    await #expect(throws: CaptureError.permissionDenied) {
        let _: String = try await cache.withRetry(
            displayID: 1,
            shouldRetry: ScreenCaptureProvider.shouldRetryDisplayCapture(after:)
        ) { _ in
            await state.recordAttempt()
            throw CaptureError.permissionDenied
        }
    }
    #expect(await state.operationAttempts == 1)
    #expect(await state.loadCount == 2)

    // Explicit invalidate forces a reload on next access
    await cache.invalidate()
    let afterInvalidate = try #require(await cache.entry(for: 1))
    #expect(afterInvalidate.filter == "filter-v3")
    #expect(await state.loadCount == 3)

    // SCStreamError.userDeclined is never retried
    let declinedError = NSError(
        domain: SCStreamErrorDomain,
        code: SCStreamError.userDeclined.rawValue
    )
    #expect(ScreenCaptureProvider.shouldRetryDisplayCapture(after: declinedError) == false)
    #expect(ScreenCaptureProvider.shouldRetryDisplayCapture(after: CancellationError()) == false)
    #expect(ScreenCaptureProvider.shouldRetryDisplayCapture(after: TransientCaptureFailure()) == true)
}

@Test("DisplayFilterCache discards stale in-flight refresh results after invalidate")
func displayFilterCacheDiscardsStaleInFlightRefresh() async throws {
    let state = MockFilterLoaderState()
    let cache = DisplayFilterCache<String> {
        try await state.nextEntries(holdFirstLoad: true)
    }

    let warmTask = Task { await cache.warmUp() }
    // Wait until the first load reaches the gate
    while await state.loadCount == 0 {
        await Task.yield()
    }

    // Screen parameters changed while load #1 was still running
    await cache.invalidate()
    await state.releaseGate()
    await warmTask.value

    // Next read must trigger a fresh load instead of returning the discarded generation
    let fresh = try #require(await cache.entry(for: 1))
    #expect(await state.loadCount == 2)
    #expect(fresh.filter == "filter-v2")
}

@Test("Overlay panels are non-activating and support both frozen and transparent selection views")
@MainActor func nonActivatingOverlayPanelsAndFrozenLayers() throws {
    _ = NSApplication.shared
    let rect = CGRect(x: 0, y: 0, width: 400, height: 300)

    let selectionPanel = SelectionOverlayController.makeOverlayPanel(contentRect: rect)
    #expect(selectionPanel.styleMask.contains(.borderless))
    #expect(selectionPanel.styleMask.contains(.nonactivatingPanel))
    #expect(selectionPanel.level == .screenSaver)
    #expect(selectionPanel.canBecomeKey)
    #expect(!selectionPanel.canBecomeMain)
    #expect(!selectionPanel.hidesOnDeactivate)

    let windowPanel = WindowSelectionOverlayController.makeOverlayPanel(contentRect: rect)
    #expect(windowPanel.styleMask.contains(.borderless))
    #expect(windowPanel.styleMask.contains(.nonactivatingPanel))
    #expect(windowPanel.level == .screenSaver)
    #expect(windowPanel.canBecomeKey)
    #expect(!windowPanel.canBecomeMain)
    #expect(!windowPanel.hidesOnDeactivate)

    let frozenImage = try makeSolidImage(width: 40, height: 30, r: 100, g: 150, b: 200)

    // SelectionOverlayView: transparent path (long capture) vs frozen path (region capture)
    let selectionView = SelectionOverlayView(frame: rect)
    #expect(!selectionView.hasVisibleFrozenImage)
    selectionView.frozenImage = frozenImage
    #expect(selectionView.hasVisibleFrozenImage)
    selectionView.frozenImage = nil
    #expect(!selectionView.hasVisibleFrozenImage)

    // WindowSelectionOverlayView: frozen layer mounts cleanly when provided and hides when nil
    let candidate = WindowCaptureCandidate(id: 42, frame: CGRect(x: 10, y: 10, width: 100, height: 80), title: "Video", applicationName: "Player", layer: 0)
    let windowView = WindowSelectionOverlayView(frame: rect, candidates: [candidate], frozenImage: frozenImage)
    #expect(windowView.hasVisibleFrozenImage)
    windowView.frozenImage = nil
    #expect(!windowView.hasVisibleFrozenImage)

    // Mounting or unmounting a hidden overlay must not overwrite the previous
    // cursor before it can be saved, or after it has already been restored.
    NSCursor.pointingHand.push()
    defer { NSCursor.pop() }
    for (panel, view) in [(selectionPanel, selectionView as NSView), (windowPanel, windowView as NSView)] {
        panel.contentView = view
        #expect(NSCursor.current == .pointingHand)
        panel.contentView = nil
        #expect(NSCursor.current == .pointingHand)
    }

    // Escape monitor cleanly toggles active state
    let monitor = OverlayEscapeMonitor()
    #expect(!monitor.isActive)
    monitor.start(onEscape: {})
    #expect(monitor.isActive)
    monitor.stop()
    #expect(!monitor.isActive)
}

@Test("Region window targets exclude Luma, desktop helpers and other screens, and clip across displays")
func regionWindowBounds() throws {
    let screen = CGRect(x: -1280, y: 1080, width: 1280, height: 720)
    func target(_ rect: CGRect, owner: pid_t = 123, layer: Int = 0, alpha: Double = 1) -> RegionWindowTarget? {
        RegionWindowTarget.target(from: [
            kCGWindowNumber as String: NSNumber(value: 10),
            kCGWindowOwnerPID as String: NSNumber(value: owner),
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: rect.dictionaryRepresentation
        ], screen: screen, primaryMaxY: 1080)
    }
    let rect = CGRect(x: -300, y: -500, width: 400, height: 280)
    let hit = try #require(target(rect))
    #expect(hit.frame == CGRect(x: 980, y: 220, width: 300, height: 280))
    #expect(hit.id == 10 && hit.owner == 123)
    #expect(target(rect, owner: ProcessInfo.processInfo.processIdentifier) == nil)
    #expect(target(rect, layer: 24) == nil)
    #expect(target(rect, alpha: 0) == nil)
    #expect(target(rect.offsetBy(dx: 0, dy: 700)) == nil)
    #expect(target(.zero) == nil)
}

@Test("Only frozen regions snap, frontmost wins and a drag cannot turn back into a click")
@MainActor func regionWindowGestures() throws {
    _ = NSApplication.shared
    let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
    let panel = SelectionOverlayController.makeOverlayPanel(contentRect: rect)
    defer { panel.close() }
    let image = try makeSolidImage(width: 40, height: 30, r: 0, g: 0, b: 255)
    let front = RegionWindowTarget(id: 1, owner: 17, frame: CGRect(x: 50, y: 40, width: 160, height: 100))
    let back = RegionWindowTarget(id: 2, owner: 18, frame: rect)
    let point = CGPoint(x: 70, y: 60)
    func event(_ type: NSEvent.EventType, _ location: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                       windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 1))
    }
    var result: RegionSelection?
    var cancelled = false
    func overlay(frozen: Bool = true) -> SelectionOverlayView {
        result = nil
        cancelled = false
        let view = SelectionOverlayView(frame: rect)
        view.frozenImage = frozen ? image : nil
        panel.contentView = view
        view.onComplete = { result = $0 }
        view.onCancel = { cancelled = true }
        return view
    }

    let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let click = overlay()
    let mask = try #require(click.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first { $0.fillRule == .evenOdd })
    let border = try #require(click.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first { $0 !== mask })
    let label = try #require(click.subviews.first { $0 is NSTextField }?.layer)
    let layers = [border, mask, label]
    click.installWindowTargets([front, back], at: point)
    #expect(click.hoveredWindow == front)
    #expect(layers.allSatisfy { $0.animation(forKey: "windowSnap") == nil })
    click.mouseMoved(with: try event(.mouseMoved, CGPoint(x: 300, y: 200)))
    #expect(click.hoveredWindow == back)
    #expect(border.path?.boundingBoxOfPath == back.frame)
    for layer in layers {
        #expect((layer.animation(forKey: "windowSnap") != nil) == motion)
    }
    click.mouseMoved(with: try event(.mouseMoved, point))
    #expect(click.hoveredWindow == front)
    #expect(border.path?.boundingBoxOfPath == front.frame)
    click.mouseDown(with: try event(.leftMouseDown, point))
    #expect(layers.allSatisfy { $0.animation(forKey: "windowSnap") == nil })
    click.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 71, y: 61)))
    #expect(result == .window(front) && !cancelled)

    let drag = overlay()
    drag.installWindowTargets([front, back], at: CGPoint(x: 300, y: 200))
    drag.mouseMoved(with: try event(.mouseMoved, point))
    drag.mouseDown(with: try event(.leftMouseDown, point))
    drag.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 20, y: 12)))
    #expect(drag.hoveredWindow == nil)
    #expect(drag.layer?.sublayers?.allSatisfy { $0.animation(forKey: "windowSnap") == nil } == true)
    drag.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 20, y: 12)))
    #expect(result == .rectangle(CGRect(x: 20, y: 12, width: 50, height: 48)))

    let returned = overlay()
    returned.installWindowTargets([front], at: point)
    returned.mouseDown(with: try event(.leftMouseDown, point))
    returned.mouseDragged(with: try event(.leftMouseDragged, .zero))
    returned.mouseUp(with: try event(.leftMouseUp, point))
    #expect(cancelled && result == nil)

    let late = overlay()
    late.mouseDown(with: try event(.leftMouseDown, point))
    late.installWindowTargets([front], at: point)
    #expect(late.hoveredWindow == nil)
    late.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 110, y: 90)))
    #expect(result == .rectangle(CGRect(x: 70, y: 60, width: 40, height: 30)))

    let outside = overlay()
    outside.installWindowTargets([front], at: point)
    outside.mouseMoved(with: try event(.mouseMoved, .zero))
    #expect(outside.hoveredWindow == nil)
    outside.mouseDown(with: try event(.leftMouseDown, .zero))
    outside.mouseUp(with: try event(.leftMouseUp, .zero))
    #expect(cancelled && result == nil)

    let cancel = overlay()
    cancel.installWindowTargets([front], at: point)
    cancel.rightMouseDown(with: try event(.rightMouseDown, point))
    #expect(cancelled && result == nil)

    let transparent = overlay(frozen: false)
    transparent.installWindowTargets([front], at: point)
    #expect(transparent.hoveredWindow == nil)
    transparent.mouseDown(with: try event(.leftMouseDown, point))
    transparent.mouseUp(with: try event(.leftMouseUp, point))
    #expect(cancelled && result == nil)
}

@Test("Long capture requests only the selected display pixels and preserves odd dimensions")
func longRegionConfiguration() throws {
    let size = CGSize(width: 1920, height: 1080)
    let rect = CGRect(x: 12.5, y: 20, width: 600.5, height: 400.5)
    let config = try ScreenCaptureProvider.longCaptureConfiguration(size: size, scale: 2, selection: rect)
    #expect(config.width == 1201 && config.height == 801)
    #expect(config.sourceRect == CGRect(x: 12.5, y: 659.5, width: 600.5, height: 400.5))
    #expect(!config.showsCursor && !config.capturesAudio)
    #expect(throws: CaptureError.self) {
        try ScreenCaptureProvider.longCaptureConfiguration(size: size, scale: 1, selection: .zero)
    }
}

@Test("Live long capture crops the isolated test panel before stitching",
      .enabled(if: ProcessInfo.processInfo.environment["LUMA_WINDOW_TEST"] == "1"))
@MainActor func liveLongRegion() async throws {
    _ = NSApplication.shared
    try #require(CGPreflightScreenCaptureAccess())
    let screen = try #require(NSScreen.main)
    let area = CGRect(x: 71, y: 103, width: 171, height: 125)
    let frame = area.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
    let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.backgroundColor = .blue
    panel.hasShadow = false
    panel.animationBehavior = .none
    panel.orderFrontRegardless()
    panel.display()
    defer { panel.close() }
    try await Task.sleep(for: .milliseconds(250))
    let content = try await ScreenCaptureProvider.fetchShareableContent()
    let display = try #require(content.displays.first { $0.displayID == screen.recordingID })
    let window = try #require(content.windows.first { $0.windowID == panel.windowNumber })
    let filter = SendableContentFilter(value: SCContentFilter(display: display, including: [window]))
    let id = display.displayID
    let size = CGSize(width: display.width, height: display.height)
    let cache = DisplayFilterCache<SendableContentFilter> {
        [id: DisplayFilterEntry(displayID: id, filter: filter, pointSize: size)]
    }
    let sampler = LongCaptureRegionSampler(displayID: id, screenSize: screen.frame.size, filterCache: cache)
    let (image, scale) = try await sampler.captureNext(selection: area)
    let processor = LongCaptureProcessor()
    let result = try await processor.begin(image: image, scale: scale)
    let output = try await processor.finish(result.canvas)
    #expect(output.width == Int(area.width * scale) && output.height == Int(area.height * scale))
    for (x, y) in [(2, 2), (output.width - 3, output.height - 3)] {
        let pixel = try sampleRGBA(output, x: x, y: y)
        #expect(pixel.2 > 180 && pixel.0 < 80 && pixel.3 == 255)
    }
}
