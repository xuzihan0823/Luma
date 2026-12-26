import CoreGraphics

public struct PixelCoordinateMapper: Sendable, Equatable {
    public let pointSize: CGSize
    public let scale: Double

    public init(pointSize: CGSize, scale: Double) {
        self.pointSize = pointSize
        self.scale = max(1, scale)
    }

    public func pixelRect(for pointRect: CGRect) -> CGRect {
        let bounds = CGRect(origin: .zero, size: pointSize)
        let clipped = pointRect.intersection(bounds)
        guard clipped.isNull == false, clipped.isEmpty == false else { return .zero }

        return CGRect(
            x: floor(clipped.minX * scale),
            y: floor((pointSize.height - clipped.maxY) * scale),
            width: ceil(clipped.width * scale),
            height: ceil(clipped.height * scale)
        ).integral
    }
}
