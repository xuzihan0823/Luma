import Foundation

public enum LongCaptureLimits {
    public static let maxOutputHeight = 200_000

    // Leave room for the stored strips, the output bitmap, and encoding buffers to coexist.
    public static let maxBitmapBytes = Int(min(ProcessInfo.processInfo.physicalMemory / 32, 384 * 1024 * 1024))

    public static func heightLimit(width: Int) -> Int {
        guard width > 0 else { return 0 }
        return min(maxOutputHeight, maxBitmapBytes / 4 / width)
    }
}

/// Downsampled per-row luma fingerprint for fast, scrollbar-tolerant vertical overlap matching.
public struct LumaFrameSignature: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let sampleColumns: Int
    /// Row-major `height * sampleColumns` luma values in 0...255.
    public let samples: [UInt8]

    public init(width: Int, height: Int, sampleColumns: Int, samples: [UInt8]) {
        self.width = width
        self.height = height
        self.sampleColumns = sampleColumns
        self.samples = samples
    }

    fileprivate func canCompare(to other: Self) -> Bool {
        width > 0 && width == other.width && height >= 24 && height == other.height
            && sampleColumns > 0 && sampleColumns == other.sampleColumns
            && height <= min(samples.count, other.samples.count) / sampleColumns
    }

    /// Builds a signature from an RGBA8 or BGRA8 pixel buffer (top-left row order).
    public static func fromPixelBuffer(
        data: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        isBGRA: Bool = false,
        sampleColumns: Int = 64
    ) -> LumaFrameSignature? {
        guard width > 0, height > 0, bytesPerRow > 0, width <= bytesPerRow / 4,
              height <= data.count / bytesPerRow else { return nil }
        let cols = max(8, min(sampleColumns, width))
        // Exclude outermost margins (especially right scrollbar zone) from matching.
        let minX = Int(Double(width) * 0.05)
        let maxX = max(minX + 1, Int(Double(width) * 0.88))
        let spanX = max(1, maxX - minX)

        var xOffsets = [Int](repeating: 0, count: cols)
        for col in 0..<cols {
            let x = cols == 1
                ? minX
                : min(width - 1, minX + (col * spanX) / (cols - 1))
            xOffsets[col] = x * 4
        }

        var samples = [UInt8](repeating: 0, count: height * cols)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = rawBuffer.count
            for y in 0..<height {
                let rowBase = y * bytesPerRow
                let dstBase = y * cols
                for col in 0..<cols {
                    let idx = rowBase + xOffsets[col]
                    guard idx + 2 < count else { continue }
                    let r: Int
                    let g: Int
                    let b: Int
                    if isBGRA {
                        b = Int(base[idx])
                        g = Int(base[idx + 1])
                        r = Int(base[idx + 2])
                    } else {
                        r = Int(base[idx])
                        g = Int(base[idx + 1])
                        b = Int(base[idx + 2])
                    }
                    samples[dstBase + col] = UInt8((r * 77 + g * 150 + b * 29) >> 8)
                }
            }
        }

        return LumaFrameSignature(width: width, height: height, sampleColumns: cols, samples: samples)
    }
}

/// Vertical bounds (top-left pixel coordinates) describing the actually scrolling middle region
/// and clean interior seam lines safely away from sticky headers, footers, and floating overlays.
public struct ScrollSeamLayout: Equatable, Sendable {
    public let frameHeight: Int
    public let activeTop: Int
    public let activeBottom: Int
    public let topSeamY: Int
    public let bottomSeamY: Int

    public init(frameHeight: Int, activeTop: Int, activeBottom: Int) {
        let safeHeight = max(1, frameHeight)
        let clampedTop = max(0, min(safeHeight - 1, activeTop))
        let clampedBottom = max(clampedTop + 1, min(safeHeight, activeBottom))
        let activeHeight = clampedBottom - clampedTop

        self.frameHeight = safeHeight
        self.activeTop = clampedTop
        self.activeBottom = clampedBottom
        // Place stitch seams comfortably inside the scrolling band so sticky headers,
        // sticky chat composers, fade gradients, and floating scroll-to-bottom buttons
        // remain exclusively in topCap / bottomCap and never repeat in the body.
        self.topSeamY = min(clampedBottom - 1, clampedTop + Int(Double(activeHeight) * 0.16))
        self.bottomSeamY = max(
            self.topSeamY + 1,
            min(clampedBottom, clampedTop + Int(Double(activeHeight) * 0.66))
        )
    }

    public var activeHeight: Int {
        activeBottom - activeTop
    }

    /// Maximum single-frame downward scroll that fits cleanly inside `activeTop ..< bottomSeamY`.
    public var maxDownwardSliceHeight: Int {
        max(1, bottomSeamY - activeTop)
    }

    /// Maximum single-frame upward scroll that fits cleanly inside `topSeamY ..< activeBottom`.
    public var maxUpwardSliceHeight: Int {
        max(1, activeBottom - topSeamY)
    }
}

public enum ScrollMotionMatch: Equatable, Sendable {
    /// Content did not move meaningfully.
    case unchanged
    /// User scrolled down (content moved up inside the viewport by `pixels`).
    case scrolledDown(pixels: Int, confidence: Double, activeBand: Range<Int>)
    /// User scrolled up (content moved down inside the viewport by `pixels`).
    case scrolledUp(pixels: Int, confidence: Double, activeBand: Range<Int>)
    /// Could not confidently align (scrolled too fast, uniform region, or scene changed).
    case noMatch
}

/// Uncertain reversals need two frames measured against the same committed signature.
/// Ambiguous matches never advance the canvas, even when the last direction is known.
public struct ScrollDirectionHysteresis: Sendable {
    private var lastDirection: Int = 0
    private var pendingDirection: Int = 0

    public init() {}

    public mutating func filter(_ motion: ScrollMotionMatch) -> ScrollMotionMatch {
        let direction: Int
        let needsConfirmation: Bool
        switch motion {
        case let .scrolledDown(pixels, confidence, _):
            direction = 1
            needsConfirmation = confidence < 0.85 || pixels < 8
        case let .scrolledUp(pixels, confidence, _):
            direction = -1
            needsConfirmation = confidence < 0.85 || pixels < 8
        case .noMatch, .unchanged:
            pendingDirection = 0
            return motion
        }
        if direction == -lastDirection, needsConfirmation, pendingDirection != direction {
            pendingDirection = direction
            return .unchanged
        }
        lastDirection = direction
        pendingDirection = 0
        return motion
    }
}

public struct BidirectionalOverlapMatcher: Sendable {
    public init() {}

    /// Detects the vertical range of rows that actually changed between two frames,
    /// automatically excluding fixed/sticky headers and footers (e.g., navbars, chat composers).
    public func detectActiveScrollBand(
        previous: LumaFrameSignature,
        current: LumaFrameSignature
    ) -> Range<Int>? {
        guard previous.canCompare(to: current) else { return nil }

        let height = previous.height
        let cols = previous.sampleColumns
        let minChangedCols = max(3, cols / 18)

        var rowChanged = [Bool](repeating: false, count: height)
        var changedRowCount = 0

        for y in 0..<height {
            let base = y * cols
            var changedCols = 0
            for col in 0..<cols {
                let diff = Int(previous.samples[base + col]) - Int(current.samples[base + col])
                if (diff < 0 ? -diff : diff) > 8 {
                    changedCols += 1
                    if changedCols >= minChangedCols {
                        break
                    }
                }
            }
            if changedCols >= minChangedCols {
                rowChanged[y] = true
                changedRowCount += 1
            }
        }

        // Ignore completely static frames or tiny cursor blinks / badge ticks.
        guard changedRowCount >= max(6, height / 60) else {
            return nil
        }

        // Find first and last moving rows supported by at least 2 active rows in a 4-row window.
        var firstMoving: Int?
        for y in 0..<height where rowChanged[y] {
            let upper = min(height, y + 4)
            var hits = 0
            for k in y..<upper where rowChanged[k] { hits += 1 }
            if hits >= 2 {
                firstMoving = y
                break
            }
        }

        var lastMoving: Int?
        for y in stride(from: height - 1, through: 0, by: -1) where rowChanged[y] {
            let lower = max(0, y - 3)
            var hits = 0
            for k in lower...y where rowChanged[k] { hits += 1 }
            if hits >= 2 {
                lastMoving = y
                break
            }
        }

        guard let top = firstMoving, let bottom = lastMoving else {
            return nil
        }

        let bandBottom = min(height, bottom + 1)
        let bandHeight = bandBottom - top
        guard bandHeight >= max(48, height / 5) else {
            return nil
        }
        return top..<bandBottom
    }

    public func match(
        previous: LumaFrameSignature,
        current: LumaFrameSignature,
        constrainedBand: Range<Int>? = nil,
        maxDownwardShift: Int? = nil,
        maxUpwardShift: Int? = nil
    ) -> ScrollMotionMatch {
        guard previous.canCompare(to: current) else { return .noMatch }

        guard let detectedBand = detectActiveScrollBand(previous: previous, current: current) else {
            return .unchanged
        }

        let activeBand: Range<Int>
        if let constrainedBand {
            guard constrainedBand.lowerBound >= 0, constrainedBand.upperBound <= previous.height else { return .noMatch }
            let lower = max(detectedBand.lowerBound, constrainedBand.lowerBound)
            let upper = min(detectedBand.upperBound, constrainedBand.upperBound)
            if upper - lower >= max(48, previous.height / 5) {
                activeBand = lower..<upper
            } else {
                activeBand = constrainedBand
            }
        } else {
            activeBand = detectedBand
        }

        let bandTop = activeBand.lowerBound
        let bandHeight = activeBand.count
        guard bandHeight >= 32 else { return .noMatch }

        let zeroMAD = meanAbsoluteDiff(
            previous: previous,
            current: current,
            previousStartRow: bandTop,
            currentStartRow: bandTop,
            overlapRows: bandHeight,
            maxSampleRows: 40
        )
        if zeroMAD < 1.8 {
            return .unchanged
        }

        let minShift = max(3, bandHeight / 180)
        let defaultMaxShift = Int(Double(bandHeight) * 0.72)
        let maxShift = min(defaultMaxShift, bandHeight - 24)
        // Search every integer displacement on a sparse grid. Stepping by several pixels
        // can skip the true shift and expose just one of several identical list rows.
        func score(_ shift: Int, rows: Int, stride: Int) -> Double {
            meanAbsoluteDiff(
                previous: previous, current: current,
                previousStartRow: bandTop + max(0, shift),
                currentStartRow: bandTop + max(0, -shift),
                overlapRows: bandHeight - abs(shift),
                maxSampleRows: rows, columnStride: stride
            )
        }
        var candidates: [(shift: Int, mad: Double)] = []
        candidates.reserveCapacity(maxShift * 2)
        let columnStride = max(1, previous.sampleColumns / 8)
        for shift in -maxShift...maxShift where shift != 0 {
            candidates.append((shift, score(shift, rows: 20, stride: columnStride)))
        }
        candidates.sort { $0.mad < $1.mad }
        let refined = candidates.prefix(12).map { candidate in
            (shift: candidate.shift, mad: score(candidate.shift, rows: 96, stride: 1))
        }.sorted { $0.mad < $1.mad }
        guard let best = refined.first, best.mad < 10.5, best.mad < zeroMAD * 0.62 else { return .noMatch }
        let bestShift = best.shift
        let bestMAD = best.mad

        // Compare like-for-like scores, including perfect ties (zero vs zero). A shift
        // beyond a seam is still evidence of ambiguity, never a reason to pick its alias.
        if let rival = refined.first(where: { abs($0.shift - bestShift) > 2 || $0.shift.signum() != bestShift.signum() }),
           rival.mad - bestMAD <= max(0.35, min(2.5, bestMAD * 0.47)) {
            return .noMatch
        }
        guard abs(bestShift) >= minShift else { return .unchanged }
        let bound = bestShift > 0 ? maxDownwardShift : maxUpwardShift
        guard abs(bestShift) <= (bound ?? defaultMaxShift) else { return .noMatch }

        let confidence = max(0, min(1, 1.0 - (bestMAD / 12.0)))
        if bestShift > 0 {
            return .scrolledDown(pixels: bestShift, confidence: confidence, activeBand: activeBand)
        } else {
            return .scrolledUp(pixels: -bestShift, confidence: confidence, activeBand: activeBand)
        }
    }

    private func meanAbsoluteDiff(
        previous: LumaFrameSignature,
        current: LumaFrameSignature,
        previousStartRow: Int,
        currentStartRow: Int,
        overlapRows: Int,
        maxSampleRows: Int,
        columnStride: Int = 1
    ) -> Double {
        guard overlapRows > 0 else { return .greatestFiniteMagnitude }
        let cols = previous.sampleColumns
        let rowCount = min(overlapRows, maxSampleRows)
        var total = 0
        var samples = 0

        for i in 0..<rowCount {
            let offset = rowCount == 1
                ? 0
                : (i * (overlapRows - 1)) / (rowCount - 1)
            let prevBase = (previousStartRow + offset) * cols
            let currBase = (currentStartRow + offset) * cols
            // Stagger the sampled columns across rows to cover sparse text and dividers.
            var col = i % columnStride
            while col < cols {
                let diff = Int(previous.samples[prevBase + col]) - Int(current.samples[currBase + col])
                total += diff < 0 ? -diff : diff
                samples += 1
                col += columnStride
            }
        }

        return samples == 0 ? .greatestFiniteMagnitude : Double(total) / Double(samples)
    }
}

/// Tracks the virtual viewport position inside an expanding vertical long-capture canvas so
/// scrolling down appends only unseen bottom pixels, scrolling up prepends only unseen top pixels,
/// and scrolling back over already-captured content never duplicates strips.
public struct LongCaptureCanvasTracker: Equatable, Sendable {
    public enum UpdateAction: Equatable, Sendable {
        case none
        case appendBottom(pixelHeight: Int)
        case prependTop(pixelHeight: Int)
        case limitReached
    }

    public let frameHeight: Int
    public let maxTotalHeight: Int
    public private(set) var totalHeight: Int
    /// Current viewport top offset from the top of the stitched canvas (in pixels).
    public private(set) var viewportTop: Int
    public private(set) var stitchedUpdates: Int = 1

    public init(frameHeight: Int, maxTotalHeight: Int = LongCaptureLimits.maxOutputHeight) {
        let safeHeight = max(1, frameHeight)
        self.frameHeight = safeHeight
        self.maxTotalHeight = max(safeHeight, maxTotalHeight)
        self.totalHeight = safeHeight
        self.viewportTop = 0
    }

    public var normalizedViewportRange: (start: Double, end: Double) {
        guard totalHeight > 0 else { return (0, 1) }
        let start = Double(viewportTop) / Double(totalHeight)
        let end = Double(viewportTop + frameHeight) / Double(totalHeight)
        return (max(0, min(1, start)), max(0, min(1, end)))
    }

    public var lengthMultiplier: Double {
        guard frameHeight > 0 else { return 1 }
        return Double(totalHeight) / Double(frameHeight)
    }

    public mutating func apply(_ motion: ScrollMotionMatch) -> UpdateAction {
        switch motion {
        case .unchanged, .noMatch:
            return .none

        case let .scrolledDown(pixels, _, _):
            guard pixels > 0 else { return .none }
            guard pixels <= maxTotalHeight - frameHeight - viewportTop else { return .limitReached }
            let targetTop = viewportTop + pixels
            let targetBottom = targetTop + frameHeight
            if targetBottom <= totalHeight {
                viewportTop = targetTop
                return .none
            }
            let overflow = targetBottom - totalHeight
            totalHeight += overflow
            viewportTop = targetTop
            stitchedUpdates += 1
            return .appendBottom(pixelHeight: overflow)

        case let .scrolledUp(pixels, _, _):
            guard pixels > 0 else { return .none }
            let targetTop = viewportTop - pixels
            if targetTop >= 0 {
                viewportTop = targetTop
                return .none
            }
            let prepend = -targetTop
            guard prepend <= maxTotalHeight - totalHeight else { return .limitReached }
            totalHeight += prepend
            viewportTop = 0
            stitchedUpdates += 1
            return .prependTop(pixelHeight: prepend)
        }
    }
}
