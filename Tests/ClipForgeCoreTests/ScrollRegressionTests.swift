import ClipForgeCore
import Foundation
import Testing

private func listSignature(offset: Int, repeating: Bool, noise: Int = 0) -> LumaFrameSignature {
    let height = 960
    let columns = 64
    var samples = [UInt8]()
    samples.reserveCapacity(height * columns)
    for y in 0..<height {
        let row = (y + offset) % 48
        let item = (y + offset) / 48
        for x in 0..<columns {
            let ink = row > 8 && row < 36 && x > 2 && x < (repeating ? 40 : 15 + (item * 13) % 33)
            let value = ink ? (x * 3 + row + (repeating ? 0 : item * 19)) % 155 : (row < 47 ? 255 : 170)
            samples.append(UInt8(clamping: value - (x + y) % (noise + 1)))
        }
    }
    return LumaFrameSignature(width: 640, height: height, sampleColumns: columns, samples: samples)
}

@Test("Periodic 48 px lists must not be stitched at an arbitrary alias", arguments: [29, 43, 67, 83, 115])
func repeatedListRejectsAmbiguousOffsets(_ delta: Int) {
    let matcher = BidirectionalOverlapMatcher()
    let first = listSignature(offset: 0, repeating: true)
    let next = listSignature(offset: delta, repeating: true)
    #expect(matcher.match(previous: first, current: next) == .noMatch)
    #expect(matcher.match(previous: next, current: first) == .noMatch)
    #expect(matcher.match(previous: first, current: next, maxDownwardShift: 50, maxUpwardShift: 50) == .noMatch)
}

@Test("Small luminance variations do not make repeated rows unique")
func noisyRepeatedListStillRejectsAmbiguity() {
    let first = listSignature(offset: 0, repeating: true)
    let next = listSignature(offset: 67, repeating: true, noise: 2)
    #expect(BidirectionalOverlapMatcher().match(previous: first, current: next) == .noMatch)
}

@Test("Distinct list items retain the exact signed shift", arguments: [29, 43, 67, 83, 115])
func distinctListPreservesDirection(_ delta: Int) {
    let matcher = BidirectionalOverlapMatcher()
    let first = listSignature(offset: 0, repeating: false)
    let next = listSignature(offset: delta, repeating: false)
    guard case let .scrolledDown(down, _, _) = matcher.match(previous: first, current: next),
          case let .scrolledUp(up, _, _) = matcher.match(previous: next, current: first) else {
        Issue.record("Expected an unambiguous match in each direction")
        return
    }
    #expect(down == delta)
    #expect(up == delta)
    #expect(matcher.match(previous: first, current: next, maxDownwardShift: delta - 1) == .noMatch)
}

@Test("Weak reversals require consecutive evidence and cannot override an ambiguous match")
func scrollReversalHysteresis() {
    let down = ScrollMotionMatch.scrolledDown(pixels: 90, confidence: 0.95, activeBand: 0..<480)
    let up = ScrollMotionMatch.scrolledUp(pixels: 30, confidence: 0.68, activeBand: 0..<480)
    let tiny = ScrollMotionMatch.scrolledDown(pixels: 5, confidence: 1, activeBand: 0..<480)
    var gate = ScrollDirectionHysteresis()
    #expect(gate.filter(down) == down)
    #expect(gate.filter(up) == .unchanged)
    #expect(gate.filter(.noMatch) == .noMatch)
    #expect(gate.filter(up) == .unchanged)
    #expect(gate.filter(up) == up)
    #expect(gate.filter(tiny) == .unchanged)
    #expect(gate.filter(.unchanged) == .unchanged)
    #expect(gate.filter(tiny) == .unchanged)
    #expect(gate.filter(down) == down)
}

@Test("Long capture height is capped by both pixel height and RGBA storage")
func longCaptureHeightBudget() {
    #expect(LongCaptureLimits.heightLimit(width: 64) == 200_000)
    #expect(LongCaptureLimits.heightLimit(width: 0) == 0)
    #expect(LongCaptureLimits.heightLimit(width: .max) == 0)
    let width = 3840
    let height = LongCaptureLimits.heightLimit(width: width)
    #expect(height * width * 4 <= LongCaptureLimits.maxBitmapBytes)
    #expect((height + 1) * width * 4 > LongCaptureLimits.maxBitmapBytes)
    var tracker = LongCaptureCanvasTracker(frameHeight: 960, maxTotalHeight: height)
    let overshoot = ScrollMotionMatch.scrolledDown(pixels: height - 959, confidence: 1, activeBand: 0..<960)
    #expect(tracker.apply(overshoot) == .limitReached)
    #expect(tracker.apply(.scrolledDown(pixels: .max, confidence: 1, activeBand: 0..<960)) == .limitReached)
    #expect(tracker.apply(.scrolledUp(pixels: .max, confidence: 1, activeBand: 0..<960)) == .limitReached)
    #expect(tracker.totalHeight == 960)
    #expect(tracker.viewportTop == 0)
}

@Test("Incomplete samples and out-of-bounds bands cannot be used as scroll evidence")
func scrollInputBounds() {
    let previous = listSignature(offset: 0, repeating: false)
    let current = listSignature(offset: 40, repeating: false)
    let truncated = LumaFrameSignature(width: 640, height: 960, sampleColumns: 64, samples: [1, 2])
    let matcher = BidirectionalOverlapMatcher()
    #expect(matcher.match(previous: previous, current: truncated) == .noMatch)
    #expect(matcher.match(previous: previous, current: current, constrainedBand: -10..<10) == .noMatch)
    #expect(LumaFrameSignature.fromPixelBuffer(data: Data([0, 1]), width: 1, height: 2, bytesPerRow: 4) == nil)
}
