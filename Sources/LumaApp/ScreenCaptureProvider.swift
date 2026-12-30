import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import LumaCore

struct SendableContentFilter: @unchecked Sendable {
    let value: SCContentFilter
}

struct DisplayFilterEntry<Filter: Sendable>: Sendable {
    let displayID: CGDirectDisplayID
    let filter: Filter
    let pointSize: CGSize
}

actor DisplayFilterCache<Filter: Sendable> {
    typealias Loader = @Sendable () async throws -> [CGDirectDisplayID: DisplayFilterEntry<Filter>]

    private let loader: Loader
    private var entries: [CGDirectDisplayID: DisplayFilterEntry<Filter>] = [:]
    private var generation: UInt64 = 0
    private var inFlightRefresh: (generation: UInt64, task: Task<[CGDirectDisplayID: DisplayFilterEntry<Filter>], Error>)?

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    func invalidate() {
        generation &+= 1
        entries.removeAll()
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
    }

    func warmUp() async {
        _ = try? await refreshIfNeeded(force: false)
    }

    func entry(for displayID: CGDirectDisplayID, forceRefresh: Bool = false) async throws -> DisplayFilterEntry<Filter>? {
        if !forceRefresh, let cached = entries[displayID] {
            return cached
        }
        let refreshed = try await refreshIfNeeded(force: forceRefresh)
        return refreshed[displayID] ?? refreshed.values.first
    }

    func withRetry<T: Sendable>(
        displayID: CGDirectDisplayID,
        shouldRetry: @Sendable (Error) -> Bool,
        operation: @Sendable (DisplayFilterEntry<Filter>) async throws -> T
    ) async throws -> T {
        let usedCachedEntry = entries[displayID] != nil
        guard let initialEntry = try await entry(for: displayID, forceRefresh: false) else {
            throw CaptureError.unavailable(L10n.text("没有找到可用显示器。"))
        }
        do {
            return try await operation(initialEntry)
        } catch {
            guard usedCachedEntry, shouldRetry(error) else {
                throw error
            }
            invalidate()
            guard let refreshedEntry = try await entry(for: displayID, forceRefresh: true) else {
                throw CaptureError.unavailable(L10n.text("没有找到可用显示器。"))
            }
            return try await operation(refreshedEntry)
        }
    }

    private func refreshIfNeeded(force: Bool) async throws -> [CGDirectDisplayID: DisplayFilterEntry<Filter>] {
        if !force, entries.isEmpty == false {
            return entries
        }
        let targetGeneration = generation
        if let inFlight = inFlightRefresh, inFlight.generation == targetGeneration {
            return try await inFlight.task.value
        }

        let loader = self.loader
        let task = Task { try await loader() }
        inFlightRefresh = (targetGeneration, task)
        do {
            let loaded = try await task.value
            if generation == targetGeneration {
                entries = loaded
                inFlightRefresh = nil
            }
            return loaded
        } catch {
            if generation == targetGeneration {
                inFlightRefresh = nil
            }
            throw error
        }
    }
}

private struct CapturedDisplayFrame: @unchecked Sendable {
    let image: CGImage
    let scale: Double
    let pointSize: CGSize
}

struct ScreenCaptureProvider: CaptureProvider {
    private let assetDirectory: URL
    private let showRegionHint: @MainActor @Sendable () -> Bool
    private let onLongCaptureAction: (@MainActor @Sendable (LongCaptureCompletionAction) -> Void)?
    private let displayFilterCache: DisplayFilterCache<SendableContentFilter>

    static let sharedDisplayFilterCache = DisplayFilterCache<SendableContentFilter> {
        let shareableContent = try await fetchShareableContent()
        return makeDisplayFilterEntries(from: shareableContent)
    }

    static func warmUpDisplayFilterCache() async {
        guard CGPreflightScreenCaptureAccess() else { return }
        await sharedDisplayFilterCache.warmUp()
    }

    static func invalidateDisplayFilterCache() async {
        await sharedDisplayFilterCache.invalidate()
    }

    init(
        assetDirectory: URL = AssetStore.defaultRootURL,
        showRegionHint: @escaping @MainActor @Sendable () -> Bool = { false },
        onLongCaptureAction: (@MainActor @Sendable (LongCaptureCompletionAction) -> Void)? = nil,
        displayFilterCache: DisplayFilterCache<SendableContentFilter> = ScreenCaptureProvider.sharedDisplayFilterCache
    ) {
        self.assetDirectory = assetDirectory
        self.showRegionHint = showRegionHint
        self.onLongCaptureAction = onLongCaptureAction
        self.displayFilterCache = displayFilterCache
    }

    func capture(mode: CaptureMode) async throws -> CaptureAsset {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }

        if mode == .longCapture {
            let screenInfo = await currentScreenInfo()
            let screenFrame = screenInfo.frame
            guard screenFrame != .zero else {
                throw CaptureError.unavailable(L10n.text("没有找到可用显示器。"))
            }
            let visibleFrame = screenInfo.visibleFrame == .zero ? screenFrame : screenInfo.visibleFrame

            // Pre-fetch the ScreenCaptureKit filter inside the sampler actor while the user
            // drags the selection so the overlay appears immediately with zero IPC wait.
            let sampler = LongCaptureRegionSampler(
                displayID: screenInfo.displayID,
                screenSize: screenFrame.size,
                filterCache: displayFilterCache
            )
            let prefetchTask = Task { await sampler.prefetchFilter() }
            let selection: CGRect
            do {
                selection = try await SelectionOverlayController.select(screenFrame: screenFrame)
            } catch {
                prefetchTask.cancel()
                throw error
            }

            let globalSelectionRect = CGRect(
                x: screenFrame.origin.x + selection.origin.x,
                y: screenFrame.origin.y + selection.origin.y,
                width: selection.width,
                height: selection.height
            )

            let outcome = try await ManualLongCaptureController.capture(
                globalSelectionRect: globalSelectionRect,
                visibleScreenFrame: visibleFrame,
                captureFrame: {
                    try await sampler.captureNext(selection: selection)
                }
            )
            await onLongCaptureAction?(outcome.action)
            let raster = outcome.raster
            if raster.horizontal {
                let id = UUID()
                try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
                let url = AssetStore.stagingURL(in: assetDirectory, for: id)
                do {
                    try StreamingPNG.writeHorizontal(raster, to: url)
                } catch is RedactionRendererError {
                    throw CaptureError.unavailable(L10n.text("无法写入 PNG 文件。"))
                }
                return CaptureAsset(id: id, mode: mode, pixelWidth: raster.width, pixelHeight: raster.height,
                                    scale: outcome.scale, fileURL: url)
            }
            return try makeAsset(image: raster.image(), mode: mode, scale: outcome.scale)
        }

        if mode == .window {
            let shareableContent = try await Self.fetchShareableContent()
            let currentProcessID = ProcessInfo.processInfo.processIdentifier
            let candidates = Self.windowCandidates(shareableContent)
            // Frozen desktops are only for hit testing and highlighting. Their pixels
            // can include unrelated windows covering the selected one.
            let frozenByDisplay = try await captureAllFrozenDisplays(shareableContent: shareableContent)
            let selectedID = try await WindowSelectionOverlayController.select(
                candidates: candidates,
                frozenImages: frozenByDisplay
            )
            guard let original = shareableContent.windows.first(where: { $0.windowID == selectedID }),
                  let owner = original.owningApplication?.processID, owner != currentProcessID else {
                throw CaptureError.unavailable(L10n.text("无法确认所选窗口，请重新选择。"))
            }
            return try await captureSelectedWindow(id: selectedID, owner: owner)
        }

        let screenInfo = await currentScreenInfo()
        let displayID = screenInfo.displayID
        let captured = try await displayFilterCache.withRetry(
            displayID: displayID,
            shouldRetry: Self.shouldRetryDisplayCapture(after:)
        ) { entry in
            let frame = try await Self.captureFrame(filter: entry.filter.value, pointSize: entry.pointSize)
            return CapturedDisplayFrame(image: frame.image, scale: frame.scale, pointSize: entry.pointSize)
        }

        if mode == .display {
            return try makeAsset(image: captured.image, mode: mode, scale: captured.scale)
        }

        guard mode == .region else {
            throw CaptureError.unavailable(L10n.text("窗口截图和长截图仍在开发中。"))
        }

        let screenFrame = screenInfo.frame == .zero
            ? CGRect(origin: .zero, size: captured.pointSize)
            : screenInfo.frame
        let selection = try await SelectionOverlayController.selectRegion(
            screenFrame: screenFrame, frozenImage: captured.image, showHint: showRegionHint()
        )
        let rect: CGRect
        switch selection {
        case let .window(target):
            return try await captureSelectedWindow(id: target.id, owner: target.owner)
        case let .rectangle(selected):
            rect = selected
        }
        let mapper = PixelCoordinateMapper(pointSize: screenFrame.size, scale: captured.scale)
        let pixelRect = mapper.pixelRect(for: rect)

        guard let cropped = captured.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable(L10n.text("选区超出屏幕范围。"))
        }
        let materialized = try materialize(cropped)
        return try makeAsset(image: materialized, mode: mode, scale: captured.scale)
    }

    private func captureSelectedWindow(id: CGWindowID, owner: pid_t) async throws -> CaptureAsset {
        let current = try await Self.fetchShareableContent()
        guard owner != ProcessInfo.processInfo.processIdentifier,
              let window = current.windows.first(where: {
                  $0.windowID == id && $0.isOnScreen && $0.owningApplication?.processID == owner
              }) else {
            throw CaptureError.unavailable(L10n.text("所选窗口已经关闭或不可见。"))
        }
        let captured = try await Self.captureWindow(window)
        try Task.checkCancellation()
        return try makeAsset(image: captured.image, mode: .window, scale: captured.scale)
    }

    static func shouldRetryDisplayCapture(after error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let captureError = error as? CaptureError, captureError == .permissionDenied {
            return false
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.userDeclined.rawValue {
            return false
        }
        return true
    }

    fileprivate static func makeDisplayFilterEntries(
        from content: SCShareableContent
    ) -> [CGDirectDisplayID: DisplayFilterEntry<SendableContentFilter>] {
        var entries: [CGDirectDisplayID: DisplayFilterEntry<SendableContentFilter>] = [:]
        for display in content.displays {
            let filter = SendableContentFilter(value: makeDisplayFilter(display: display, content: content))
            entries[display.displayID] = DisplayFilterEntry(
                displayID: display.displayID,
                filter: filter,
                pointSize: CGSize(width: display.width, height: display.height)
            )
        }
        return entries
    }

    static func fetchShareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch let error as NSError where error.domain == SCStreamErrorDomain && error.code == SCStreamError.userDeclined.rawValue {
            throw CaptureError.permissionDenied
        }
    }

    private func currentScreenInfo() async -> (displayID: CGDirectDisplayID, frame: CGRect, visibleFrame: CGRect) {
        await MainActor.run {
            let mouseLocation = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? CGMainDisplayID()
            return (displayID, screen?.frame ?? .zero, screen?.visibleFrame ?? .zero)
        }
    }

    private func captureAllFrozenDisplays(
        shareableContent: SCShareableContent
    ) async throws -> [CGDirectDisplayID: CGImage] {
        let entries = Self.makeDisplayFilterEntries(from: shareableContent)
        guard !entries.isEmpty else { throw CaptureError.unavailable(L10n.text("没有找到可用显示器。")) }
        return try await withThrowingTaskGroup(of: (CGDirectDisplayID, CGImage).self) { group in
            for (id, entry) in entries {
                group.addTask {
                    let frame = try await Self.captureFrame(filter: entry.filter.value, pointSize: entry.pointSize)
                    return (id, frame.image)
                }
            }
            var frames: [CGDirectDisplayID: CGImage] = [:]
            for try await (id, image) in group { frames[id] = image }
            return frames
        }
    }

    static func windowCandidates(_ shareableContent: SCShareableContent) -> [WindowCaptureCandidate] {
        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        return shareableContent.windows
            .filter { $0.isOnScreen && $0.owningApplication != nil && $0.owningApplication?.processID != currentProcessID }
            .map {
                WindowCaptureCandidate(
                    id: $0.windowID,
                    frame: $0.frame,
                    title: $0.title ?? L10n.text("未命名窗口"),
                    applicationName: $0.owningApplication?.applicationName ?? "",
                    layer: $0.windowLayer
                )
            }
    }

    static func windowConfiguration(size: CGSize, scale: CGFloat) throws -> SCStreamConfiguration {
        let width = (size.width * scale).rounded(.up)
        let height = (size.height * scale).rounded(.up)
        guard width >= 1, height >= 1, scale >= 1,
              width <= CGFloat(LongCaptureLimits.maxOutputHeight),
              height <= CGFloat(LongCaptureLimits.heightLimit(width: Int(width))) else {
            throw CaptureError.unavailable(L10n.text("所选窗口尺寸无效或过大，请调整后重试。"))
        }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(width)
        configuration.height = Int(height)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        return configuration
    }

    static func captureWindow(_ window: SCWindow) async throws -> (image: CGImage, scale: Double) {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = max(1, CGFloat(filter.pointPixelScale))
        let configuration = try windowConfiguration(size: filter.contentRect.size, scale: scale)
        // Never fall back to a desktop crop if the selected window disappears.
        let image = try await captureImage(filter: filter, configuration: configuration)
        return (image, scale)
    }

    static func makeDisplayFilter(
        display: SCDisplay,
        content: SCShareableContent
    ) -> SCContentFilter {
        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == currentProcessID }
        if excludedApps.isEmpty == false {
            return SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        }
        let excludedWindows = content.windows.filter {
            $0.owningApplication?.processID == currentProcessID
        }
        return SCContentFilter(display: display, excludingWindows: excludedWindows)
    }

    // Only the live long-capture sampler can crop at the source. Frozen region
    // capture still needs the full display until the user finishes selecting.
    static func longCaptureConfiguration(size: CGSize, scale: Double, selection: CGRect) throws -> SCStreamConfiguration {
        guard scale.isFinite, scale >= 1 else {
            throw CaptureError.unavailable(L10n.text("显示器缩放比例无效。"))
        }
        let pixels = PixelCoordinateMapper(pointSize: size, scale: scale).pixelRect(for: selection)
        guard !pixels.isEmpty, let width = Int(exactly: pixels.width),
              pixels.height <= CGFloat(LongCaptureLimits.heightLimit(width: width)) else {
            throw CaptureError.unavailable(L10n.text("长截图区域超出范围，请重新选择。"))
        }
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                                   width: pixels.width / scale, height: pixels.height / scale)
        config.width = width
        config.height = Int(pixels.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        return config
    }

    fileprivate static func captureFrame(
        filter: SCContentFilter,
        pointSize: CGSize
    ) async throws -> (image: CGImage, scale: Double) {
        let displayScale = max(1, Double(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(pointSize.width * displayScale))
        configuration.height = max(1, Int(pointSize.height * displayScale))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.capturesAudio = false

        let image = try await captureImage(filter: filter, configuration: configuration)
        return (image, displayScale)
    }

    private func makeAsset(image: CGImage, mode: CaptureMode, scale: Double) throws -> CaptureAsset {
        let id = UUID()
        return CaptureAsset(
            id: id,
            mode: mode,
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: scale,
            fileURL: try writePNG(image: image, id: id)
        )
    }

    fileprivate static func materialize(_ image: CGImage) throws -> CGImage {
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.unavailable(L10n.text("无法物化选区图像。"))
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else {
            throw CaptureError.unavailable(L10n.text("无法生成选区图像。"))
        }
        return result
    }

    private func materialize(_ image: CGImage) throws -> CGImage {
        try Self.materialize(image)
    }

    fileprivate static func captureImage(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            ) { image, error in
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.userDeclined.rawValue {
                        continuation.resume(throwing: CaptureError.permissionDenied)
                    } else {
                        continuation.resume(throwing: error)
                    }
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: CaptureError.unavailable(L10n.text("屏幕采集没有返回图像。")))
                }
            }
        }
    }

    private func writePNG(image: CGImage, id: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)

        let url = AssetStore.stagingURL(in: assetDirectory, for: id)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.unavailable(L10n.text("无法创建 PNG 输出。"))
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw CaptureError.unavailable(L10n.text("无法写入 PNG 文件。"))
        }
        return url
    }
}

actor LongCaptureRegionSampler {
    private let displayID: CGDirectDisplayID
    private let screenSize: CGSize
    private let filterCache: DisplayFilterCache<SendableContentFilter>
    private var cachedFilter: SendableContentFilter?
    private var cachedPointSize: CGSize = .zero

    init(
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        filterCache: DisplayFilterCache<SendableContentFilter> = ScreenCaptureProvider.sharedDisplayFilterCache
    ) {
        self.displayID = displayID
        self.screenSize = screenSize
        self.filterCache = filterCache
    }

    func prefetchFilter() async {
        _ = try? await resolveFilter()
    }

    func captureNext(selection: CGRect) async throws -> (image: CGImage, scale: Double) {
        let (filter, pointSize) = try await resolveFilter()
        guard pointSize == screenSize else {
            throw CaptureError.unavailable(L10n.text("显示器分辨率已改变，请重新选择。"))
        }
        let scale = max(1, Double(filter.value.pointPixelScale))
        let config = try ScreenCaptureProvider.longCaptureConfiguration(
            size: screenSize, scale: scale, selection: selection
        )
        let image = try await ScreenCaptureProvider.captureImage(filter: filter.value, configuration: config)
        guard image.width == config.width, image.height == config.height else {
            throw CaptureError.unavailable(L10n.text("长截图选区尺寸已改变，请重新选择。"))
        }
        if LongCaptureProcessor.isBGRA(image) { return (image, scale) }
        return (try ScreenCaptureProvider.materialize(image), scale)
    }

    private func resolveFilter() async throws -> (SendableContentFilter, CGSize) {
        if let cachedFilter {
            return (cachedFilter, cachedPointSize)
        }
        guard let entry = try await filterCache.entry(for: displayID), entry.displayID == displayID else {
            throw CaptureError.unavailable(L10n.text("显示器已经断开。"))
        }
        cachedFilter = entry.filter
        cachedPointSize = entry.pointSize
        return (entry.filter, entry.pointSize)
    }
}
