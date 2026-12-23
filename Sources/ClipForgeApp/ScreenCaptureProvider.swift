import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import ClipForgeCore

struct ScreenCaptureProvider: CaptureProvider {
    private let assetDirectory: URL
    private let onLongCaptureAction: (@MainActor @Sendable (LongCaptureCompletionAction) -> Void)?

    init(
        assetDirectory: URL = AssetStore.defaultRootURL,
        onLongCaptureAction: (@MainActor @Sendable (LongCaptureCompletionAction) -> Void)? = nil
    ) {
        self.assetDirectory = assetDirectory
        self.onLongCaptureAction = onLongCaptureAction
    }

    func capture(mode: CaptureMode) async throws -> CaptureAsset {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }

        let shareableContent = try await fetchShareableContent()
        if mode == .longCapture {
            let screenInfo = await currentScreenInfo()
            let displayID = screenInfo.displayID
            guard let display = shareableContent.displays.first(where: { $0.displayID == displayID })
                    ?? shareableContent.displays.first else {
                throw CaptureError.unavailable("没有找到可用显示器。")
            }

            let screenFrame = screenInfo.frame == .zero
                ? CGRect(x: 0, y: 0, width: display.width, height: display.height)
                : screenInfo.frame
            let visibleFrame = screenInfo.visibleFrame == .zero ? screenFrame : screenInfo.visibleFrame
            let selection = try await SelectionOverlayController.select(screenFrame: screenFrame)
            let globalSelectionRect = CGRect(
                x: screenFrame.origin.x + selection.origin.x,
                y: screenFrame.origin.y + selection.origin.y,
                width: selection.width,
                height: selection.height
            )

            let sampler = LongCaptureRegionSampler(
                displayID: display.displayID,
                selection: selection,
                screenSize: screenFrame.size
            )

            let outcome = try await ManualLongCaptureController.capture(
                globalSelectionRect: globalSelectionRect,
                visibleScreenFrame: visibleFrame,
                captureFrame: {
                    try await sampler.captureNext()
                }
            )
            await onLongCaptureAction?(outcome.action)
            return try makeAsset(image: outcome.image, mode: mode, scale: outcome.scale)
        }

        if mode == .window {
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
            let selectedID = try await WindowSelectionOverlayController.select(candidates: candidates)
            guard let window = shareableContent.windows.first(where: { $0.windowID == selectedID }) else {
                throw CaptureError.unavailable("所选窗口已经关闭。")
            }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            let frame = try await captureFrame(filter: filter, pointSize: window.frame.size)
            return try makeAsset(image: frame.image, mode: mode, scale: frame.scale)
        }

        let screenInfo = await currentScreenInfo()
        let displayID = screenInfo.displayID
        guard let display = shareableContent.displays.first(where: { $0.displayID == displayID })
                ?? shareableContent.displays.first else {
            throw CaptureError.unavailable("没有找到可用显示器。")
        }

        let frame = try await captureFrame(display: display)
        if mode == .display {
            return try makeAsset(image: frame.image, mode: mode, scale: frame.scale)
        }

        guard mode == .region else {
            throw CaptureError.unavailable("窗口截图和长截图仍在开发中。")
        }

        let screenFrame = screenInfo.frame == .zero
            ? CGRect(x: 0, y: 0, width: display.width, height: display.height)
            : screenInfo.frame
        let selection = try await SelectionOverlayController.select(screenFrame: screenFrame, frozenImage: frame.image)
        let mapper = PixelCoordinateMapper(pointSize: screenFrame.size, scale: frame.scale)
        let pixelRect = mapper.pixelRect(for: selection)

        guard let cropped = frame.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("选区超出屏幕范围。")
        }
        let materialized = try materialize(cropped)
        return try makeAsset(image: materialized, mode: mode, scale: frame.scale)
    }

    private func fetchShareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.current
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

    private func captureFrame(display: SCDisplay) async throws -> (image: CGImage, scale: Double) {
        let content = try await SCShareableContent.current
        let excludedWindows = content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }
        let currentDisplay = content.displays.first(where: { $0.displayID == display.displayID }) ?? display
        let filter = SCContentFilter(display: currentDisplay, excludingWindows: excludedWindows)
        return try await captureFrame(filter: filter, pointSize: CGSize(width: currentDisplay.width, height: currentDisplay.height))
    }

    private func captureFrame(displayID: CGDirectDisplayID) async throws -> (image: CGImage, scale: Double) {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.unavailable("显示器已经断开。")
        }
        return try await captureFrame(display: display)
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

    private func captureFrame(filter: SCContentFilter, pointSize: CGSize) async throws -> (image: CGImage, scale: Double) {
        try await Self.captureFrame(filter: filter, pointSize: pointSize)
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
                    continuation.resume(throwing: error)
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
    private let selection: CGRect
    private let screenSize: CGSize
    private var cachedFilter: SCContentFilter?
    private var cachedPointSize: CGSize = .zero

    init(displayID: CGDirectDisplayID, selection: CGRect, screenSize: CGSize) {
        self.displayID = displayID
        self.selection = selection
        self.screenSize = screenSize
    }

    func captureNext() async throws -> (image: CGImage, scale: Double) {
        let (filter, pointSize) = try await resolveFilter()
        let displayScale = max(1, Double(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(pointSize.width * displayScale))
        configuration.height = max(1, Int(pointSize.height * displayScale))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.capturesAudio = false

        let fullImage: CGImage = try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            ) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: CaptureError.unavailable("屏幕采集没有返回图像。"))
                }
            }
        }
        let mapper = PixelCoordinateMapper(pointSize: screenSize, scale: displayScale)
        let pixelRect = mapper.pixelRect(for: selection)
        guard let cropped = fullImage.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("长截图区域超出显示器范围。")
        }
        return (try ScreenCaptureProvider.materialize(cropped), displayScale)
    }

    private func resolveFilter() async throws -> (SCContentFilter, CGSize) {
        if let cachedFilter {
            return (cachedFilter, cachedPointSize)
        }
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.unavailable("显示器已经断开。")
        }
        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == currentProcessID }
        let filter: SCContentFilter
        if excludedApps.isEmpty == false {
            filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        } else {
            let excludedWindows = content.windows.filter {
                $0.owningApplication?.processID == currentProcessID
            }
            filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        }
        let pointSize = CGSize(width: display.width, height: display.height)
        cachedFilter = filter
        cachedPointSize = pointSize
        return (filter, pointSize)
    }
}
