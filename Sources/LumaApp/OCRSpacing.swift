import CoreGraphics
import Foundation
@preconcurrency import Vision

/// Vision may return adjacent character boxes even when the source contains
/// a space. Use them only to locate a boundary, then measure the source ink.
enum OCRSpacing {
    static func restore(_ candidate: VNRecognizedText, bounds: CGRect, in image: CGImage) -> String {
        let text = candidate.string
        let boundaries = candidates(in: text)
        guard !boundaries.isEmpty, boundaries.count <= 24 else { return text }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let rect = CGRect(x: bounds.minX * width, y: (1 - bounds.maxY) * height,
                          width: bounds.width * width, height: bounds.height * height)
            .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isEmpty, rect.width <= 8192, (12...512).contains(rect.height),
              let line = image.cropping(to: rect), let profile = InkProfile(line) else { return text }

        var spaces = Set<String.Index>()
        for index in boundaries {
            let previous = text.index(before: index)
            let next = text.index(after: index)
            guard let left = try? candidate.boundingBox(for: previous..<index)?.boundingBox,
                  let right = try? candidate.boundingBox(for: index..<next)?.boundingBox,
                  left.midX < right.midX, abs(left.midY - right.midY) < bounds.height * 0.35,
                  abs(left.maxX - right.minX) * width < rect.height * 0.6 else { continue }
            let x = (left.maxX + right.minX) * width / 2 - rect.minX
            if profile.hasSpace(at: Int(x.rounded())) {
                spaces.insert(index)
            }
        }
        return inserting(spaces, at: boundaries, in: text)
    }

    static func inserting(_ spaces: Set<String.Index>, at boundaries: [String.Index], in text: String) -> String {
        guard !spaces.isEmpty else { return text }
        var accepted = spaces
        // A narrow glyph can leave a large bearing on just one side. If a
        // Latin or numeric run is enclosed in Han, require evidence on both sides.
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            if text[start..<end].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
               !(spaces.contains(start) && spaces.contains(end)) {
                accepted.remove(start)
                accepted.remove(end)
            }
        }
        var result = ""
        var start = text.startIndex
        for index in boundaries where accepted.contains(index) {
            result += text[start..<index] + " "
            start = index
        }
        result += text[start...]
        return result
    }

    static func candidates(in text: String) -> [String.Index] {
        guard OCRReading.containsHan(text) else { return [] }
        var result: [String.Index] = []
        let tokens = text.split { $0.isWhitespace || "，。！？；：（）【】、".contains($0) }
        for token in tokens {
            // Leave paths, addresses, identifiers and code alone. Allow a
            // product followed by a decimal version only at its leading digit.
            if token.contains(".") {
                if token.range(of: #"^[A-Za-z]{2,}[0-9]+(?:\.[0-9]+)+$"#, options: .regularExpression) != nil,
                   let firstDigit = token.firstIndex(where: \.isNumber) {
                    result.append(firstDigit)
                }
                continue
            }
            guard token.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
            for i in token.indices.dropFirst() {
                let a = token[token.index(before: i)], b = token[i]
                if a.isASCII != b.isASCII && OCRReading.containsHan(String(a.isASCII ? b : a)) {
                    result.append(i)
                }
            }
        }
        return result
    }

    struct InkProfile {
        private let ink: [UInt8]
        private let threshold: Double
        private let tolerance: Int

        init?(_ image: CGImage) {
            let w = image.width, h = image.height
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                  let data = context.data else { return nil }
            defer { withExtendedLifetime(context) {} } // The context owns the pixel buffer.
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let pixels = data.assumingMemoryBound(to: UInt8.self)
            // Estimate the background from the most frequent luminance band.
            // Measuring absolute contrast works on light and dark surfaces.
            // Independent counters avoid a dependency chain across runs of flat background.
            var histogram = [Int](repeating: 0, count: 4 * 32)
            for i in 0..<(w * h) {
                histogram[(i & 3) * 32 + Int(pixels[i] >> 3)] += 1
            }
            for i in 0..<32 {
                histogram[i] += histogram[i + 32] + histogram[i + 64] + histogram[i + 96]
            }
            guard let mode = (0..<32).max(by: { histogram[$0] < histogram[$1] }),
                  histogram[mode] >= w * h / 3 else { return nil }
            let background = mode * 8 + 4
            // Equivalent to abs(pixel - background) >= 72 without per-pixel widening.
            let low = UInt8(clamping: background - 71)
            let high = UInt8(clamping: background + 71)
            var columns = [UInt8](repeating: 0, count: w)
            var top = h, bottom = 0
            for y in 0..<h {
                var active: UInt8 = 0
                let row = pixels.advanced(by: y * w)
                for x in 0..<w {
                    let value: UInt8 = row[x] < low || row[x] > high ? 1 : 0
                    columns[x] |= value
                    active |= value
                }
                if active != 0 {
                    top = min(top, y)
                    bottom = y
                }
            }
            let height = bottom - top + 1
            guard height >= 10 else { return nil }
            guard let first = columns.firstIndex(of: 1), let last = columns.lastIndex(of: 1) else { return nil }
            let gaps = columns[first...last].split(separator: 1).map(\.count).sorted()
            guard gaps.count >= 2 else { return nil }
            ink = columns
            // Short labels may have no within-word gap to use as a baseline.
            // Otherwise estimate ordinary tracking from the lower third of the
            // gaps so that a few existing spaces don't raise the threshold.
            threshold = gaps.count < 4
                ? max(5, Double(height) * 0.36)
                : max(4, Double(height) * 0.28, Double(gaps[gaps.count / 3]) * 1.8)
            tolerance = max(1, height / 7)
        }

        func hasSpace(at x: Int) -> Bool {
            guard x > 0, x < ink.count else { return false }
            // Vision's estimated boundary can land just inside a stroke.
            var i = max(0, x - tolerance)
            while i < min(ink.count, x + tolerance) {
                if ink[i] != 0 {
                    i += 1
                    continue
                }
                var start = i
                while start > 0 && ink[start - 1] == 0 { start -= 1 }
                while i < ink.count && ink[i] == 0 { i += 1 }
                if start > 0 && i < ink.count && Double(i - start) >= threshold { return true }
            }
            return false
        }
    }
}
