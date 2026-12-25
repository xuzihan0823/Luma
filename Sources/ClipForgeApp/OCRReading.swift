import ClipForgeCore
import Foundation

/// Alternate reads must describe the same region. Only replace a local token or
/// accept a technical reading that agrees on the non-whitespace characters.
enum OCRReading {
    static func suspicious(_ text: String) -> Bool {
        text.contains("\u{FFFD}") || text.split(whereSeparator: \.isWhitespace).contains { word in
            let symbols = word.filter { "#·»«*".contains($0) }.count
            let accented = word.unicodeScalars.contains { (0x00C0...0x00FF).contains($0.value) }
            let digits = word.contains(where: \.isNumber)
            return (symbols > 0 && (accented || digits || symbols > 1)) || (accented && digits)
        }
    }

    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
    }

    static func repairHan(_ text: String, alternative: String) -> String {
        guard suspicious(text), containsHan(alternative) else { return text }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard let start = tokens.firstIndex(where: { suspicious(String($0)) }) else { return text }
        var first = start
        if start > 0 && tokens[start].first.map({ "#·".contains($0) }) == true && tokens[start - 1].count <= 3 {
            first -= 1
        }
        let token = tokens[first]
        let prefix = text[..<token.startIndex]
        // A corrupted token can be separated by spurious spaces. Require a
        // matching prefix, and stop at the first known-good word after it.
        guard alternative.hasPrefix(prefix) else { return text }
        let tail = alternative.dropFirst(prefix.count)
        guard let replacement = tail.split(whereSeparator: \.isWhitespace).first,
              containsHan(String(replacement)) else { return text }
        if start == 0 && tokens.count == 1 { return alternative }
        if let end = tokens.dropFirst(start + 1).first(where: { !suspicious(String($0)) }) {
            guard tail.dropFirst(replacement.count).drop(while: \.isWhitespace).hasPrefix(end) else { return text }
            return String(prefix) + replacement + " " + text[end.startIndex...]
        }
        return String(prefix) + replacement
    }

    // Revision 2 can mistake Latin letters in English prose. Only substitute a
    // matching English line, never change numbers, addresses or non-Latin text.
    static func preferFastLatin(_ text: String, alternative: String) -> Bool {
        guard text.allSatisfy(\.isASCII), alternative.allSatisfy(\.isASCII),
              !text.contains("@"), !text.contains("://"),
              text.split(whereSeparator: \.isWhitespace).count >= 3 else { return false }
        // A joined pair of English words is common in the startup model.
        // Permit one new space only when all existing boundaries still match.
        var other = alternative
        if other.utf8.count == text.utf8.count + 1 {
            guard !text.contains(where: \.isNumber),
                  let gap = zip(text.indices, other.indices).first(where: { text[$0.0] != other[$0.1] })?.1,
                  other[gap] == " ", gap != other.startIndex, other.index(after: gap) != other.endIndex,
                  other[other.index(before: gap)].isLetter, other[other.index(after: gap)].isLetter else { return false }
            other.remove(at: gap)
        }
        guard text.utf8.count == other.utf8.count else { return false }
        var changes = 0
        for (a, b) in zip(text, other) where a != b {
            guard a.isLetter, b.isLetter else { return false }
            changes += 1
        }
        return changes <= max(1, text.utf8.count / 10)
    }

    static func technical(_ text: String, alternative: String, code: Bool, urlContinuation: Bool) -> String {
        guard !alternative.isEmpty else { return text }
        if code && !containsHan(text) {
            let compact = { (s: String) in s.filter { !$0.isWhitespace } }
            if compact(text) == compact(alternative) { return alternative }
        }
        if urlContinuation && !alternative.contains(where: \.isWhitespace) &&
            alternative.contains(".") && text.replacingOccurrences(of: " ", with: ".") == alternative {
            return alternative
        }
        // A mixed-script line may lose the space between a number and an email.
        // Only accept an extra separator if the suffix is otherwise identical.
        if text.contains("@"), let at = text.lastIndex(of: "@") {
            let token = text[..<at].split(whereSeparator: \.isWhitespace).last ?? ""
            if let first = token.first, first.isNumber, token.contains(where: \.isLetter),
               let altAt = alternative.lastIndex(of: "@") {
                let local = alternative[..<altAt].split(whereSeparator: \.isWhitespace).last ?? ""
                let leading = token.dropLast(local.count)
                if !local.isEmpty, token.hasSuffix(local), !leading.isEmpty, leading.allSatisfy(\.isNumber),
                   alternative.hasSuffix(" " + leading + " " + local + text[at...]) {
                    return String(text[..<token.startIndex]) + leading + " " + local + text[at...]
                }
            }
        }
        return text
    }
}

/// Each frontier contains only the preceding tile's observations. A line can
/// continue across any number of horizontal tiles, including a clipped word.
struct OCRLineCollector {
    private(set) var lines: [OCRLine] = []
    private var frontier: [Int] = []

    mutating func append(_ incoming: [OCRLine], horizontal: Bool) {
        var next: [Int] = []
        for item in incoming {
            let b = item.normalizedBounds
            var destination: Int?
            for index in frontier {
                let old = lines[index]
                let a = old.normalizedBounds
                let overlap = a.intersection(b)
                guard !overlap.isEmpty else { continue }
                if horizontal, overlap.height >= 0.65 * min(a.height, b.height),
                   a.minX < b.minX, b.maxX > a.maxX + min(a.width, b.width) * 0.04,
                   let joined = Self.stitch(old, item) {
                    lines[index] = joined
                    destination = index
                    break
                }
                guard overlap.width * overlap.height >= 0.65 * min(a.width * a.height, b.width * b.height) else {
                    continue
                }
                let clipped = !horizontal && abs(a.height - b.height) > 0.2 * max(a.height, b.height)
                if clipped ? b.height > a.height : (item.text.count, item.confidence) > (old.text.count, old.confidence) {
                    lines[index] = item
                }
                destination = index
                break
            }
            next.append(destination ?? lines.count)
            if destination == nil { lines.append(item) }
        }
        frontier = next
    }

    static func stitch(_ lhs: OCRLine, _ rhs: OCRLine) -> OCRLine? {
        let a = lhs.normalizedBounds, b = rhs.normalizedBounds
        let overlap = a.intersection(b)
        guard overlap.width > 0 else { return nil }
        // Locate an unambiguous string inside the shared area, away from both
        // crop edges. Text outside that anchor comes from the uncut side.
        func join(_ left: String, _ right: String) -> String? {
            let span = min(right.count, Int((overlap.width / b.width * Double(right.count)).rounded()))
            guard span >= 4 else { return nil }
            let length = min(16, max(4, span / 2))
            let anchor = right.dropFirst((span - length) / 2).prefix(length)
            guard let match = left.range(of: anchor, options: .backwards),
                  left.range(of: anchor) == match,
                  right.range(of: anchor)?.lowerBound == anchor.startIndex,
                  right.range(of: anchor, options: .backwards)?.lowerBound == anchor.startIndex else { return nil }
            let expected = overlap.width / a.width * Double(left.count)
            let actual = Double(left[match.lowerBound...].count + (span - length) / 2)
            guard abs(actual - expected) <= max(3, expected * 0.35) else { return nil }
            return String(left[..<match.lowerBound]) + right[anchor.startIndex...]
        }
        guard let joined = join(lhs.text, rhs.text) else { return nil }
        let original: String
        if lhs.text == lhs.originalText && rhs.text == rhs.originalText {
            original = joined
        } else {
            // A corrected anchor may be missing from the first readings.
            // Keep both fragments when we cannot safely align them.
            original = join(lhs.originalText, rhs.originalText) ?? lhs.originalText + "\n" + rhs.originalText
        }
        return OCRLine(text: joined, normalizedBounds: a.union(b),
                       confidence: min(lhs.confidence, rhs.confidence), originalText: original)
    }
}
