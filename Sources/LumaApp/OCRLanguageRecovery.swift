import LumaCore
import CoreGraphics
import Foundation
@preconcurrency import Vision

/// Look for missing rows without running a second text detector on every screenshot.
struct OCRLanguageRecovery {
    var pending: [VisionTile] = []
    private(set) var tails: [Tail] = []

    mutating func inspect(_ candidate: VNRecognizedText, box: CGRect, tile: VisionTile) {
        guard tails.count < 6, let tail = Tail(candidate, box: box, tile: tile) else { return }
        tails.append(tail)
    }

    enum Script {
        case korean, japanese

        func matches(_ text: String) -> Bool {
            let range = self == .korean ? 0xAC00...0xD7A3 : 0x3041...0x30FA
            return text.unicodeScalars.lazy.filter { range.contains(Int($0.value)) }.prefix(2).count == 2
        }
    }

    // Vision sometimes assigns a single CJK glyph most of the width of an
    // unrecognized trailing word. Re-read only that tail, never the prefix.
    struct Tail {
        let line: CGRect
        let pixels: CGRect
        let suffix: String

        init?(_ candidate: VNRecognizedText, box: CGRect, tile: VisionTile) {
            let text = candidate.string
            guard text.count >= 5, !text.contains("@"), !text.contains("://"),
                  !Script.korean.matches(text),
                  text.contains(where: { $0.isASCII && $0.isLetter }) else { return nil }
            let rect = tile.rect
            let height = box.height * rect.height
            guard height >= 12 else { return nil }
            for index in text.indices.dropLast().suffix(3) {
                let char = text[index]
                guard char.isLetter, !char.isASCII, let value = char.unicodeScalars.first?.value,
                      (0x3041...0x30FA).contains(value) || (0x3400...0x9FFF).contains(value) else { continue }
                let end = text.index(after: index)
                guard let glyph = try? candidate.boundingBox(for: index..<end)?.boundingBox,
                      glyph.width * rect.width > 1.7 * height else { continue }
                let x = glyph.minX * rect.width + height * 1.05
                let width = box.maxX * rect.width - x
                guard width > height * 2, width < height * 12 else { continue }
                line = tile.globalBounds(box)
                pixels = CGRect(x: rect.minX + x, y: rect.minY + (1 - box.maxY) * rect.height - height * 0.2,
                                width: width + height * 0.25, height: height * 1.4).integral.intersection(rect)
                suffix = String(text[end...])
                return
            }
            return nil
        }

        func apply(_ word: VNRecognizedText, to lines: inout [OCRLine]) {
            let text = word.string.trimmingCharacters(in: .whitespaces)
            guard word.confidence >= 0.9, text.count >= 3,
                  text.unicodeScalars.allSatisfy({ (0xAC00...0xD7A3).contains($0.value) }),
                  let index = lines.firstIndex(where: { $0.normalizedBounds == line && $0.text.hasSuffix(suffix) })
            else { return }
            let old = lines[index]
            let prefix = old.text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            lines[index] = OCRLine(text: prefix + " " + text, normalizedBounds: line,
                                   confidence: min(old.confidence, word.confidence), originalText: old.originalText)
        }
    }

    static func needsRead(_ image: CGImage, tile: VisionTile, lines: [OCRLine]) -> Bool {
        let area = tile.globalBounds(CGRect(x: 0, y: 0, width: 1, height: 1))
        let scale = min(1, 512.0 / Double(max(image.width, image.height)))
        let w = Int(Double(image.width) * scale), h = Int(Double(image.height) * scale)
        guard w >= 12, h >= 4 else { return false }
        var covered = [Bool](repeating: false, count: h)
        for line in lines {
            let box = line.normalizedBounds.intersection(area)
            if box.isEmpty { continue }
            if line.confidence <= 0.5 && (OCRReading.containsHan(line.text) || OCRReading.suspicious(line.text)) {
                return true
            }
            // Vision coordinates start at the bottom. Pad the mask for ascenders
            // and descenders so normal glyphs don't trigger another recognition.
            let top = (area.maxY - box.maxY) / area.height * CGFloat(h)
            let bottom = (area.maxY - box.minY) / area.height * CGFloat(h)
            let pad = max(2, Int((bottom - top) * 0.2))
            for y in max(0, Int(top) - pad)..<min(h, Int(bottom) + pad + 1) { covered[y] = true }
        }
        // Four consecutive uncovered rows are necessary for the detector below.
        // Keep the low-confidence language check above even on a fully covered tile.
        var freeRows = 0
        for masked in covered {
            freeRows = masked ? 0 : freeRows + 1
            if freeRows == 4 { break }
        }
        guard freeRows == 4, w >= 20 else { return false }
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let data = context.data else { return false }
        defer { withExtendedLifetime(context) {} }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        // A text band has multiple horizontal intensity changes over several
        // rows with quieter space on either side, unlike a solid rule or photo.
        var run = 0, span = 0
        for y in 0...h {
            var changes = 0, first = w, last = 0
            if y < h && !covered[y] {
                let row = pixels.advanced(by: w * y)
                for x in 1..<w where abs(Int(row[x]) - Int(row[x - 1])) >= 45 {
                    if changes == 0 { first = x }
                    last = x
                    changes += 1
                }
            }
            if changes >= 10 {
                run += 1
                span = max(span, last - first)
            } else {
                // Ignore small square icons and single vertical decorations.
                if (4...96).contains(run) && span >= max(18, run * 2) { return true }
                run = 0
                span = 0
            }
        }
        return false
    }

    /// A language-specific pass can hallucinate Hangul or kana over Chinese
    /// text. Admit strong script evidence only in a gap or over a weak reading.
    static func merge(_ candidates: [OCRLine], script: Script, into lines: inout [OCRLine]) {
        for candidate in candidates where candidate.confidence >= 0.8 && script.matches(candidate.text) {
            let box = candidate.normalizedBounds
            let matches = lines.indices.filter { index in
                let other = lines[index].normalizedBounds
                let overlap = box.intersection(other)
                return !overlap.isEmpty && overlap.height >= 0.55 * min(box.height, other.height)
                    && overlap.width >= 0.5 * min(box.width, other.width)
            }
            guard matches.allSatisfy({ lines[$0].confidence <= 0.5 }) else { continue }
            for index in matches.reversed() { lines.remove(at: index) }
            lines.append(candidate)
        }
    }
}
