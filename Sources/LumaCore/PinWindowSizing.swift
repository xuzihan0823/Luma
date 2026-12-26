import Foundation

public enum PinWindowSizing {
    public static func logicalImageSize(
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        fallback: CGSize
    ) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0 else { return fallback }
        let safeScale = max(1, scale)
        return CGSize(
            width: CGFloat(pixelWidth) / safeScale,
            height: CGFloat(pixelHeight) / safeScale
        )
    }

    public static func fittedSize(
        logicalSize: CGSize,
        visibleFrame: CGRect?,
        margin: CGFloat = 16
    ) -> CGSize {
        guard logicalSize.width > 0, logicalSize.height > 0 else { return logicalSize }
        guard let visibleFrame else { return logicalSize }
        let availableWidth = max(1, visibleFrame.width - margin * 2)
        let availableHeight = max(1, visibleFrame.height - margin * 2)
        let ratio = min(1, availableWidth / logicalSize.width, availableHeight / logicalSize.height)
        return CGSize(width: logicalSize.width * ratio, height: logicalSize.height * ratio)
    }

    public static func minimumWindowSize(
        for baseSize: CGSize,
        minScale: CGFloat = 0.2,
        minFloorSide: CGFloat = 48
    ) -> CGSize {
        guard baseSize.width > 0, baseSize.height > 0 else { return CGSize(width: 32, height: 32) }
        let floorScale = min(1, minFloorSide / max(baseSize.width, baseSize.height))
        let clampedMinScale = max(minScale, floorScale)
        return CGSize(width: baseSize.width * clampedMinScale, height: baseSize.height * clampedMinScale)
    }

    public static func scrollZoomFactor(deltaY: CGFloat, isPrecise: Bool) -> CGFloat {
        guard deltaY != 0 else { return 1 }
        let sensitivity: CGFloat = isPrecise ? 0.0045 : 0.06
        let clampedDelta = max(-200, min(200, deltaY))
        return exp(clampedDelta * sensitivity)
    }

    public static func zoomedFrame(
        currentFrame: CGRect,
        baseSize: CGSize,
        scaleFactor: CGFloat,
        anchorInScreen: CGPoint?,
        minScale: CGFloat = 0.2,
        maxScale: CGFloat = 5.0,
        minFloorSide: CGFloat = 48
    ) -> CGRect {
        guard currentFrame.width > 0,
              currentFrame.height > 0,
              baseSize.width > 0,
              baseSize.height > 0,
              scaleFactor.isFinite,
              scaleFactor > 0 else {
            return currentFrame
        }

        let floorScale = min(1, minFloorSide / max(baseSize.width, baseSize.height))
        let effectiveMinScale = max(minScale, floorScale)
        let effectiveMaxScale = max(effectiveMinScale, maxScale)

        let currentScale = currentFrame.width / baseSize.width
        let targetScale = max(effectiveMinScale, min(effectiveMaxScale, currentScale * scaleFactor))
        let newWidth = baseSize.width * targetScale
        let newHeight = baseSize.height * targetScale

        let anchor: CGPoint
        if let anchorInScreen, currentFrame.contains(anchorInScreen) {
            anchor = anchorInScreen
        } else {
            anchor = CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        }

        let relativeX = (anchor.x - currentFrame.minX) / currentFrame.width
        let relativeY = (anchor.y - currentFrame.minY) / currentFrame.height
        let newOriginX = anchor.x - relativeX * newWidth
        let newOriginY = anchor.y - relativeY * newHeight
        return CGRect(x: newOriginX, y: newOriginY, width: newWidth, height: newHeight)
    }

    public static func cascadedOrigin(
        size: CGSize,
        visibleFrame: CGRect,
        existingFrames: [CGRect],
        step: CGFloat = 28
    ) -> CGPoint {
        let baseX = visibleFrame.midX - size.width / 2
        let baseY = visibleFrame.midY - size.height / 2
        let minX = visibleFrame.minX
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let minY = visibleFrame.minY
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - size.height)

        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: max(minX, min(maxX, point.x)),
                y: max(minY, min(maxY, point.y))
            )
        }

        for slot in 0..<16 {
            let offset = CGFloat(slot) * step
            let candidate = clamp(CGPoint(x: baseX + offset, y: baseY - offset))
            let collides = existingFrames.contains { frame in
                abs(frame.origin.x - candidate.x) < 10 && abs(frame.origin.y - candidate.y) < 10
            }
            if !collides {
                return candidate
            }
        }
        return clamp(CGPoint(x: baseX, y: baseY))
    }
}
