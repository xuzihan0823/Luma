import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import ClipForgeCore

struct ScreenCaptureProvider: CaptureProvider {
    private let assetDirectory: URL

    init(assetDirectory: URL = AssetStore.defaultRootURL) {
        self.assetDirectory = assetDirectory
    }

    func capture(mode: CaptureMode) async throws -> CaptureAsset {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }

        let shareableContent = try await SCShareableContent.current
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
            let selection = try await SelectionOverlayController.select(screenFrame: screenFrame)
            let regionSize = selection.size
            let targetDisplayID = display.displayID
            let image = try await ManualLongCaptureController.capture(
                first: { try await self.captureRegionFrame(displayID: targetDisplayID, selection: selection, screenSize: screenFrame.size) },
                next: { try await self.captureRegionFrame(displayID: targetDisplayID, selection: selection, screenSize: screenFrame.size) }
            )
            let scale = max(1, Double(image.width) / max(1, regionSize.width))
            return try makeAsset(image: image, mode: mode, scale: scale)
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
        let selection = try await SelectionOverlayController.select(screenFrame: screenFrame)
        let mapper = PixelCoordinateMapper(pointSize: screenFrame.size, scale: frame.scale)
        let pixelRect = mapper.pixelRect(for: selection)

        guard let cropped = frame.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("选区超出屏幕范围。")
        }
        let materialized = try materialize(cropped)
        return try makeAsset(image: materialized, mode: mode, scale: frame.scale)
    }

    private func currentScreenInfo() async -> (displayID: CGDirectDisplayID, frame: CGRect) {
        await MainActor.run {
            let mouseLocation = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? CGMainDisplayID()
            return (displayID, screen?.frame ?? .zero)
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

    private func captureRegionFrame(
        displayID: CGDirectDisplayID,
        selection: CGRect,
        screenSize: CGSize
    ) async throws -> (image: CGImage, scale: Double) {
        let frame = try await captureFrame(displayID: displayID)
        let mapper = PixelCoordinateMapper(pointSize: screenSize, scale: frame.scale)
        let pixelRect = mapper.pixelRect(for: selection)
        guard let cropped = frame.image.cropping(to: pixelRect) else {
            throw CaptureError.unavailable("长截图区域超出显示器范围。")
        }
        return (try materialize(cropped), frame.scale)
    }

    private func captureFrame(filter: SCContentFilter, pointSize: CGSize) async throws -> (image: CGImage, scale: Double) {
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
        CaptureAsset(
            mode: mode,
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: scale,
            fileURL: try writePNG(image: image)
        )
    }

    private func materialize(_ image: CGImage) throws -> CGImage {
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

    private func captureImage(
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

    private func writePNG(image: CGImage) throws -> URL {
        try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)

        let url = assetDirectory.appendingPathComponent("incoming-\(UUID().uuidString).png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.unavailable("无法创建 PNG 输出。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CaptureError.unavailable("无法写入 PNG 文件。")
        }
        return url
    }
}
