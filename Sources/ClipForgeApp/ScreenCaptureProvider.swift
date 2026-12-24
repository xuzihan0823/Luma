import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import ClipForgeCore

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
            throw CaptureError.unavailable("没有找到可用显示器。")
        }
        do {
            return try await operation(initialEntry)
        } catch {
            guard usedCachedEntry, shouldRetry(error) else {
                throw error
            }
            invalidate()
            guard let refreshedEntry = try await entry(for: displayID, forceRefresh: true) else {
                throw CaptureError.unavailable("没有找到可用显示器。")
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

struct FrozenDisplayFrame: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let screenFrame: CGRect
    let image: CGImage
    let scale: Double
}

private struct CapturedDisplayFrame: @unchecked Sendable {
    let image: CGImage
    let scale: Double
    let pointSize: CGSize
}

enum FrozenWindowCropper {
    static func crop(
        windowAppKitFrame: CGRect,
        from displays: [FrozenDisplayFrame]
    ) throws -> (image: CGImage, scale: Double) {
        let intersections: [(display: FrozenDisplayFrame, globalRect: CGRect)] = displays.compactMap { display in
            let clipped = windowAppKitFrame.intersection(display.screenFrame)
            guard clipped.isNull == false, clipped.isEmpty == false, clipped.width >= 1, clipped.height >= 1 else {
                return nil
            }
            return (display, clipped)
        }

        guard let first = intersections.first else {
            throw CaptureError.unavailable("所选窗口不在可见屏幕范围内。")
        }

        if intersections.count == 1 {
            let cropped = try cropSingleDisplay(globalRect: first.globalRect, from: first.display)
            return (try ScreenCaptureProvider.materialize(cropped), first.display.scale)
        }

        let unionGlobal = intersections.dropFirst().reduce(first.globalRect) { partial, item in
            partial.union(item.globalRect)
        }
        let targetScale = max(1, intersections.map(\.display.scale).max() ?? 1)
        let canvasWidth = max(1, Int(ceil(unionGlobal.width * targetScale)))
        let canvasHeight = max(1, Int(ceil(unionGlobal.height * targetScale)))
        let colorSpace = first.display.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!

        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: canvasWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.unavailable("无法创建窗口截图画布。")
        }
        context.clear(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        for item in intersections {
            let piece = try cropSingleDisplay(globalRect: item.globalRect, from: item.display)
            let destRect = CGRect(
                x: (item.globalRect.minX - unionGlobal.minX) * targetScale,
                y: (item.globalRect.minY - unionGlobal.minY) * targetScale,
                width: item.globalRect.width * targetScale,
                height: item.globalRect.height * targetScale
            )
            context.draw(piece, in: destRect)
        }

        guard let result = context.makeImage() else {
            throw CaptureError.unavailable("无法生成窗口截图图像。")
        }
        return (result, targetScale)
    }

    private static func cropSingleDisplay(
        globalRect: CGRect,
        from display: FrozenDisplayFrame
    ) throws -> CGImage {
        let localRect = globalRect.offsetBy(
            dx: -display.screenFrame.minX,
            dy: -display.screenFrame.minY
        )
        let effectiveScaleX = display.screenFrame.width > 0
            ? Double(display.image.width) / Double(display.screenFrame.width)
            : display.scale
        let effectiveScaleY = display.screenFrame.height > 0
            ? Double(display.image.height) / Double(display.screenFrame.height)
            : display.scale
        let scale = max(1, (effectiveScaleX + effectiveScaleY) * 0.5)
        let mapper = PixelCoordinateMapper(pointSize: display.screenFrame.size, scale: scale)
        let imageBounds = CGRect(x: 0, y: 0, width: display.image.width, height: display.image.height)
        let pixelRect = mapper.pixelRect(for: localRect).intersection(imageBounds)
        guard pixelRect.isNull == false,
              pixelRect.isEmpty == false,
              let cropped = display.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("窗口选区超出屏幕范围。")
        }
        return cropped
    }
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
                throw CaptureError.unavailable("没有找到可用显示器。")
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
            return try makeAsset(image: outcome.image, mode: mode, scale: outcome.scale)
        }

        if mode == .window {
            let shareableContent = try await Self.fetchShareableContent()
            let currentProcessID = ProcessInfo.processInfo.processIdentifier
            let candidates = shareableContent.windows
                .filter { $0.isOnScreen && $0.owningApplication?.processID != currentProcessID }
                .map {
                    WindowCaptureCandidate(
                        id: $0.windowID,
                        frame: $0.frame,
                        title: $0.title ?? "未命名窗口",
                        applicationName: $0.owningApplication?.applicationName ?? "",
                        layer: $0.windowLayer
                    )
                }
            let screenSnapshot = await allScreensSnapshot()
            let frozenFrames = try await captureAllFrozenDisplays(
                shareableContent: shareableContent,
                screens: screenSnapshot.screens
            )
            let frozenByDisplay = Dictionary(
                uniqueKeysWithValues: frozenFrames.map { ($0.displayID, $0.image) }
            )
            let selectedID = try await WindowSelectionOverlayController.select(
                candidates: candidates,
                frozenImages: frozenByDisplay
            )
            guard let selectedCandidate = candidates.first(where: { $0.id == selectedID }) else {
                throw CaptureError.unavailable("所选窗口已经关闭。")
            }

            let windowAppKitFrame = selectedCandidate.appKitFrame(primaryMaxY: screenSnapshot.primaryMaxY)
            let cropped = try FrozenWindowCropper.crop(
                windowAppKitFrame: windowAppKitFrame,
                from: frozenFrames
            )
            return try makeAsset(image: cropped.image, mode: mode, scale: cropped.scale)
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
            throw CaptureError.unavailable("窗口截图和长截图仍在开发中。")
        }

        let screenFrame = screenInfo.frame == .zero
            ? CGRect(origin: .zero, size: captured.pointSize)
            : screenInfo.frame
        let selection = try await SelectionOverlayController.select(
            screenFrame: screenFrame, frozenImage: captured.image, showHint: showRegionHint()
        )
        let mapper = PixelCoordinateMapper(pointSize: screenFrame.size, scale: captured.scale)
        let pixelRect = mapper.pixelRect(for: selection)

        guard let cropped = captured.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("选区超出屏幕范围。")
        }
        let materialized = try materialize(cropped)
        return try makeAsset(image: materialized, mode: mode, scale: captured.scale)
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

    fileprivate static func fetchShareableContent() async throws -> SCShareableContent {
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

    private func allScreensSnapshot() async -> (screens: [(displayID: CGDirectDisplayID, frame: CGRect)], primaryMaxY: CGFloat) {
        await MainActor.run {
            let screens = NSScreen.screens
            let primaryMaxY = screens.first?.frame.maxY ?? 0
            let mapped = screens.map { screen -> (CGDirectDisplayID, CGRect) in
                let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                    ?? CGMainDisplayID()
                return (displayID, screen.frame)
            }
            return (mapped, primaryMaxY)
        }
    }

    private func captureAllFrozenDisplays(
        shareableContent: SCShareableContent,
        screens: [(displayID: CGDirectDisplayID, frame: CGRect)]
    ) async throws -> [FrozenDisplayFrame] {
        let displaysByID = Dictionary(
            uniqueKeysWithValues: shareableContent.displays.map { ($0.displayID, $0) }
        )
        let targets: [(displayID: CGDirectDisplayID, screenFrame: CGRect, filter: SendableContentFilter, pointSize: CGSize)] = screens.compactMap { screen in
            guard let display = displaysByID[screen.displayID] else { return nil }
            let filter = SendableContentFilter(value: Self.makeDisplayFilter(display: display, content: shareableContent))
            return (
                displayID: screen.displayID,
                screenFrame: screen.frame,
                filter: filter,
                pointSize: CGSize(width: display.width, height: display.height)
            )
        }

        guard targets.isEmpty == false else {
            throw CaptureError.unavailable("没有找到可用显示器。")
        }

        return try await withThrowingTaskGroup(of: FrozenDisplayFrame.self) { group in
            for target in targets {
                group.addTask {
                    let captured = try await Self.captureFrame(
                        filter: target.filter.value,
                        pointSize: target.pointSize
                    )
                    return FrozenDisplayFrame(
                        displayID: target.displayID,
                        screenFrame: target.screenFrame,
                        image: captured.image,
                        scale: captured.scale
                    )
                }
            }

            var frames: [FrozenDisplayFrame] = []
            frames.reserveCapacity(targets.count)
            for try await frame in group {
                frames.append(frame)
            }
            return frames
        }
    }

    fileprivate static func makeDisplayFilter(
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
            throw CaptureError.unavailable("无法物化选区图像。")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else {
            throw CaptureError.unavailable("无法生成选区图像。")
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
                    continuation.resume(throwing: CaptureError.unavailable("屏幕采集没有返回图像。"))
                }
            }
        }
    }

    private func writePNG(image: CGImage, id: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)

        let url = AssetStore.stagingURL(in: assetDirectory, for: id)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.unavailable("无法创建 PNG 输出。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw CaptureError.unavailable("无法写入 PNG 文件。")
        }
        return url
    }
}

private actor LongCaptureRegionSampler {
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
        let displayScale = max(1, Double(filter.value.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(pointSize.width * displayScale))
        configuration.height = max(1, Int(pointSize.height * displayScale))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.capturesAudio = false

        let fullImage: CGImage = try await ScreenCaptureProvider.captureImage(
            filter: filter.value,
            configuration: configuration
        )
        let mapper = PixelCoordinateMapper(pointSize: screenSize, scale: displayScale)
        let pixelRect = mapper.pixelRect(for: selection)
        guard let cropped = fullImage.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("长截图区域超出显示器范围。")
        }
        return (try ScreenCaptureProvider.materialize(cropped), displayScale)
    }

    private func resolveFilter() async throws -> (SendableContentFilter, CGSize) {
        if let cachedFilter {
            return (cachedFilter, cachedPointSize)
        }
        guard let entry = try await filterCache.entry(for: displayID) else {
            throw CaptureError.unavailable("显示器已经断开。")
        }
        cachedFilter = entry.filter
        cachedPointSize = entry.pointSize
        return (entry.filter, entry.pointSize)
    }
}
