import CoreGraphics
import Foundation
import os

/// Crops use top-left pixels. Vision returns bottom-left fractions of each crop.
struct VisionTile {
    let rect: CGRect
    let size: CGSize

    static func layout(width: Int, height: Int) -> [VisionTile] {
        let size = CGSize(width: width, height: height)
        let length = max(width, height)
        guard length > 2560, length >= 2 * min(width, height) else {
            return [VisionTile(rect: CGRect(origin: .zero, size: size), size: size)]
        }
        // Evenly distribute the cuts to avoid a tiny final strip. Adjacent tiles
        // share 512 px so a line, field or code can be seen clear of the cut.
        let count = (length + 1535) / 1536
        return VisionTile(rect: CGRect(origin: .zero, size: size), size: size).strips(count: count)
    }

    /// Split within this tile, keeping all child coordinates relative to the original image.
    func strips(count: Int) -> [VisionTile] {
        let vertical = rect.height > rect.width
        let length = Int(max(rect.width, rect.height))
        let margin = min(256, length / 4)
        return (0..<count).map { index in
            let start = max(0, length * index / count - margin)
            let end = min(length, length * (index + 1) / count + margin)
            let child = vertical
                ? CGRect(x: rect.minX, y: rect.minY + CGFloat(start), width: rect.width, height: CGFloat(end - start))
                : CGRect(x: rect.minX + CGFloat(start), y: rect.minY, width: CGFloat(end - start), height: rect.height)
            return VisionTile(rect: child, size: size)
        }
    }

    func globalBounds(_ local: CGRect) -> CGRect {
        CGRect(x: (rect.minX + local.minX * rect.width) / size.width,
               y: (size.height - rect.maxY + local.minY * rect.height) / size.height,
               width: local.width * rect.width / size.width,
               height: local.height * rect.height / size.height)
    }

    static func scan(_ image: CGImage, checkCancellation: () throws -> Void,
                     process: (VisionTile, CGImage) throws -> Void) throws {
        for tile in layout(width: image.width, height: image.height) {
            try checkCancellation()
            try autoreleasepool {
                if tile.rect.size == tile.size {
                    try process(tile, image)
                } else if let crop = image.cropping(to: tile.rect) {
                    try process(tile, crop)
                } else {
                    throw OCRServiceError.unreadableImage
                }
            }
        }
    }

    static func run<Result: Sendable>(
        on queue: DispatchQueue, _ work: @escaping @Sendable (() throws -> Void) throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    func check() throws {
                        if cancelled.withLock({ $0 }) { throw CancellationError() }
                    }
                    do {
                        try check()
                        let result = try work(check)
                        try check()
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

/// Only compare neighboring crops. A single detection in the overlap is retained
/// even if Vision missed it on the other side. Prefer the more complete box.
struct VisionTileResults<Element> {
    private(set) var values: [Element] = []
    private var previousStart = 0

    mutating func append(_ items: [Element], bounds: (Element) -> CGRect,
                         prefer: ((Element, Element) -> Bool)? = nil) {
        let start = values.count
        for item in items {
            let box = bounds(item)
            let area = box.width * box.height
            let match = (previousStart..<start).first { index in
                let other = bounds(values[index])
                let intersection = box.intersection(other)
                return !intersection.isEmpty && intersection.width * intersection.height >=
                    0.65 * min(area, other.width * other.height)
            }
            if let match {
                let old = bounds(values[match])
                if prefer?(item, values[match]) ?? (area > old.width * old.height) {
                    values[match] = item
                }
            } else {
                values.append(item)
            }
        }
        previousStart = start
    }
}
