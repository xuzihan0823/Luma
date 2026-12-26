import CoreGraphics
import Foundation

public struct OCRLine: Sendable, Equatable, Codable {
    public let text: String
    public let normalizedBounds: CGRect
    public let confidence: Float
    public let originalText: String

    public init(text: String, normalizedBounds: CGRect, confidence: Float, originalText: String? = nil) {
        self.text = text
        self.normalizedBounds = normalizedBounds
        self.confidence = confidence
        self.originalText = originalText ?? text
    }
}

/// Reconstructs reading order, visual lines, and natural paragraphs from raw
/// Vision OCR observations (normalized bottom-left origin coordinates).
public enum OCRTextLayout {
    public struct Output: Equatable, Sendable {
        public let original: String
        public let smart: String
        /// Top-left normalized rectangles in the order of nonblank output rows.
        public fileprivate(set) var originalBounds: [CGRect] = []
        public fileprivate(set) var smartBounds: [CGRect] = []
    }

    public static func reconstruct(from lines: [OCRLine]) -> String {
        prepare(lines).smart
    }

    public static func prepare(_ lines: [OCRLine]) -> Output {
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return Output(original: "", smart: "") }

        let hasUsableGeometry = nonEmpty.contains { $0.normalizedBounds.width > 0 && $0.normalizedBounds.height > 0 }
        guard hasUsableGeometry else {
            let original = nonEmpty.map(\.originalText).joined(separator: "\n")
            return Output(original: original, smart: nonEmpty.map(\.text).joined(separator: "\n"))
        }

        let boxes = nonEmpty.enumerated().map { index, line in
            LayoutBox(index: index, line: line)
        }

        let rows = groupIntoVisualRows(boxes)
        let original = rows.map { row in
            row.boxes.map { nonEmpty[$0.index].originalText }.joined(separator: row.hasTabularGap ? "\t" : " ")
        }.joined(separator: "\n")
        let regions = splitRegions(boxes)
        var bounds: [CGRect] = []
        let smart = regions.count == 1
            ? reconstructColumn(rows, bounds: &bounds)
            : regions.map { reconstructColumn(groupIntoVisualRows($0), bounds: &bounds) }.joined(separator: "\n\n")
        return Output(original: original, smart: smart, originalBounds: rows.map(\.bounds), smartBounds: bounds)
    }

    // MARK: - Geometry Model (Top-Left Normalized Space)

    private struct LayoutBox {
        let index: Int
        let text: String
        let left: Double
        let right: Double
        let top: Double
        let bottom: Double

        var width: Double { max(0, right - left) }
        var height: Double { max(0, bottom - top) }
        var midY: Double { (top + bottom) * 0.5 }

        /// Estimated horizontal width per visual character in normalized X units.
        /// Remains invariant to screenshot aspect ratio (including tall scrolling captures).
        var estimatedCharWidth: Double {
            guard width > 0 else { return 0.01 }
            return width / max(1.0, OCRTextLayout.visualCharUnits(of: text))
        }

        init(index: Int, line: OCRLine) {
            self.index = index
            self.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let rect = line.normalizedBounds
            if rect.width > 0 && rect.height > 0 {
                self.left = Double(rect.minX)
                self.right = Double(rect.maxX)
                self.top = Double(1 - rect.maxY)
                self.bottom = Double(1 - rect.minY)
            } else {
                self.left = 0
                self.right = 0
                self.top = Double(index) * 0.001
                self.bottom = self.top + 0.0005
            }
        }
    }

    private struct VisualRow {
        let boxes: [LayoutBox]
        let text: String
        let left: Double
        let right: Double
        let top: Double
        let bottom: Double
        let hasTabularGap: Bool

        var bounds: CGRect { CGRect(x: left, y: top, width: width, height: height) }

        var width: Double { max(0, right - left) }
        var height: Double { max(0, bottom - top) }
    }

    // MARK: - Recursive XY-Cut Region Splitting

    private static func splitRegions(_ boxes: [LayoutBox], depth: Int = 0) -> [[LayoutBox]] {
        guard boxes.count >= 4, depth < 4 else { return [boxes] }
        // If every line shares an X coordinate, no subset can have a column gutter.
        if let maxLeft = boxes.map(\.left).max(), let minRight = boxes.map(\.right).min(),
           maxLeft <= minRight { return [boxes] }

        // First try splitting along a clean vertical column gutter when the region
        // actually represents independent columns (sidebar + main content or multi-column prose).
        if let (leftGroup, rightGroup) = findColumnSplit(in: boxes) {
            return splitRegions(leftGroup, depth: depth + 1) + splitRegions(rightGroup, depth: depth + 1)
        }

        // If a full-width header/footer spans across columns below/above it, split horizontally
        // at a wide vertical whitespace band first so the sub-regions can then split into columns.
        if let (upperGroup, lowerGroup) = findHorizontalBandSplit(in: boxes) {
            return splitRegions(upperGroup, depth: depth + 1) + splitRegions(lowerGroup, depth: depth + 1)
        }

        return [boxes]
    }

    private static func findColumnSplit(in boxes: [LayoutBox]) -> ([LayoutBox], [LayoutBox])? {
        let valid = boxes.filter { $0.width > 0 && $0.height > 0 }
        guard valid.count >= 4 else { return nil }

        let intervals = valid
            .map { (left: $0.left, right: $0.right) }
            .sorted { $0.left < $1.left }

        let avgCharW = median(valid.map(\.estimatedCharWidth)) ?? 0.01
        let minGutter = max(0.035, avgCharW * 3.5)

        var merged: [(left: Double, right: Double)] = []
        for interval in intervals {
            if let last = merged.last, interval.left <= last.right {
                merged[merged.count - 1].right = max(last.right, interval.right)
            } else {
                merged.append(interval)
            }
        }
        guard merged.count >= 2 else { return nil }

        var bestSplitX: Double?
        var bestGap = 0.0
        for i in 0..<(merged.count - 1) {
            let gap = merged[i + 1].left - merged[i].right
            if gap >= minGutter, gap > bestGap {
                let splitX = (merged[i].right + merged[i + 1].left) * 0.5
                let leftGroup = boxes.filter { ($0.left + $0.right) * 0.5 < splitX }
                let rightGroup = boxes.filter { ($0.left + $0.right) * 0.5 >= splitX }
                if isTrueMultiColumn(left: leftGroup, right: rightGroup) {
                    bestGap = gap
                    bestSplitX = splitX
                }
            }
        }

        guard let splitX = bestSplitX else { return nil }
        let leftGroup = boxes.filter { ($0.left + $0.right) * 0.5 < splitX }
        let rightGroup = boxes.filter { ($0.left + $0.right) * 0.5 >= splitX }
        return (leftGroup, rightGroup)
    }

    private static func isTrueMultiColumn(left: [LayoutBox], right: [LayoutBox]) -> Bool {
        let leftRows = groupIntoVisualRows(left)
        let rightRows = groupIntoVisualRows(right)
        guard leftRows.count >= 2, rightRows.count >= 2 else { return false }

        // Ensure the two sides actually sit side-by-side vertically rather than stacked.
        let leftTop = leftRows.map(\.top).min() ?? 0
        let leftBottom = leftRows.map(\.bottom).max() ?? 0
        let rightTop = rightRows.map(\.top).min() ?? 0
        let rightBottom = rightRows.map(\.bottom).max() ?? 0
        let verticalOverlap = min(leftBottom, rightBottom) - max(leftTop, rightTop)
        let minSpan = min(leftBottom - leftTop, rightBottom - rightTop)
        guard minSpan > 0, verticalOverlap >= minSpan * 0.35 else { return false }

        // Guard against splitting a compact 2-column key-value table (e.g. "Size | 1200 x 600")
        // into all keys first and all values second.
        if looksLikeKeyValueTable(leftRows: leftRows, rightRows: rightRows) {
            return false
        }
        return true
    }

    private static func looksLikeKeyValueTable(leftRows: [VisualRow], rightRows: [VisualRow]) -> Bool {
        guard leftRows.count == rightRows.count else { return false }
        var alignedPairs = 0
        for (l, r) in zip(leftRows, rightRows) {
            let overlap = min(l.bottom, r.bottom) - max(l.top, r.top)
            let minH = max(0.0001, min(l.height, r.height))
            if overlap >= minH * 0.45 {
                alignedPairs += 1
            }
        }
        guard Double(alignedPairs) / Double(leftRows.count) >= 0.8 else { return false }

        // Two-column prose articles have wide columns or long lines on the left side;
        // key-value tables have short single-fragment labels on the left.
        let leftMaxWidth = leftRows.map(\.width).max() ?? 0
        let leftAvgChars = Double(leftRows.reduce(0) { $0 + $1.text.count }) / Double(leftRows.count)
        // A third column or a verbose value does not change row membership.
        if leftRows.contains(where: \.hasTabularGap) || rightRows.contains(where: \.hasTabularGap) {
            return true
        }
        return leftMaxWidth < 0.28 && leftAvgChars <= 18
    }

    private static func findHorizontalBandSplit(in boxes: [LayoutBox]) -> ([LayoutBox], [LayoutBox])? {
        let valid = boxes.filter { $0.width > 0 && $0.height > 0 }
        guard valid.count >= 5 else { return nil }

        let medianH = median(valid.map(\.height)) ?? 0.02
        let intervals = valid
            .map { (top: $0.top, bottom: $0.bottom) }
            .sorted { $0.top < $1.top }

        var merged: [(top: Double, bottom: Double)] = []
        for interval in intervals {
            if let last = merged.last, interval.top <= last.bottom {
                merged[merged.count - 1].bottom = max(last.bottom, interval.bottom)
            } else {
                merged.append(interval)
            }
        }
        guard merged.count >= 2 else { return nil }

        let minBandGap = medianH * 1.15
        let gaps = (0..<(merged.count - 1)).map { merged[$0 + 1].top - merged[$0].bottom }
        // Only probe the largest bands for spanning headers. Testing every gap
        // repeatedly re-sorts the entire document for tall, widely spaced lists.
        for i in gaps.indices.filter({ gaps[$0] >= minBandGap }).sorted(by: { gaps[$0] > gaps[$1] }).prefix(8) {
            let splitY = (merged[i].bottom + merged[i + 1].top) * 0.5
            let upper = boxes.filter { $0.midY < splitY }
            let lower = boxes.filter { $0.midY >= splitY }
            guard !upper.isEmpty, !lower.isEmpty else { continue }
            // Only perform a horizontal band split if it unlocks a clean column split in either band.
            if findColumnSplit(in: upper) != nil || findColumnSplit(in: lower) != nil {
                return (upper, lower)
            }
        }
        return nil
    }

    // MARK: - Single-Column Row Grouping & Paragraph Merging

    private static func reconstructColumn(_ rows: [VisualRow], bounds: inout [CGRect]) -> String {
        guard rows.isEmpty == false else { return "" }
        guard rows.count > 1 else {
            bounds.append(rows[0].bounds)
            return rows[0].text
        }

        if rows.filter({ looksLikeCodeLine($0.text) }).count >= max(1, (rows.count + 2) / 3),
           rows.contains(where: { $0.text.hasSuffix("{") || $0.text.hasPrefix("def ") ||
               $0.text.hasPrefix("func ") || $0.text.hasSuffix(":") || $0.text.hasPrefix("import ") }) {
            bounds.append(contentsOf: rows.map(\.bounds))
            return codeBlock(rows)
        }
        // Keep repeated field records and aligned table rows separate.
        if rows.allSatisfy({ $0.hasTabularGap || isField($0.text) }) ||
            (rows.count >= 3 && rows.allSatisfy({ endsWithSentencePunctuation($0.text) && $0.text.count <= 60 })) {
            bounds.append(contentsOf: rows.map(\.bounds))
            return rows.map(\.text).joined(separator: "\n")
        }

        let lineHeights = rows.map(\.height).filter { $0 > 0 }
        let medianHeight = median(lineHeights) ?? 0.02

        var positiveGaps: [Double] = []
        for i in 1..<rows.count {
            let gap = rows[i].top - rows[i - 1].bottom
            if gap >= -medianHeight * 0.25 && gap <= medianHeight * 1.8 {
                positiveGaps.append(max(0, gap))
            }
        }
        let typicalLineGap = median(positiveGaps) ?? (medianHeight * 0.35)

        let blockLeft = rows.map(\.left).min() ?? 0
        let blockRight = rows.map(\.right).max() ?? 1
        let blockWidth = max(0.05, blockRight - blockLeft)

        bounds.append(rows[0].bounds)
        var output = rows[0].text
        var currentParagraphMaxRight = rows[0].right

        for i in 1..<rows.count {
            let prev = rows[i - 1]
            let curr = rows[i]
            let decision = mergeDecision(
                prev: prev,
                curr: curr,
                paragraphMaxRight: max(currentParagraphMaxRight, curr.right),
                blockWidth: blockWidth,
                typicalLineGap: typicalLineGap
            )

            switch decision {
            case .mergeInline:
                bounds[bounds.count - 1] = bounds[bounds.count - 1].union(curr.bounds)
                joinAcrossWrappedLines(&output, previous: prev.text, next: curr.text)
                currentParagraphMaxRight = max(currentParagraphMaxRight, curr.right)
            case .lineBreak:
                bounds.append(curr.bounds)
                output += "\n" + curr.text
                currentParagraphMaxRight = curr.right
            case .paragraphBreak:
                bounds.append(curr.bounds)
                output += "\n\n" + curr.text
                currentParagraphMaxRight = curr.right
            }
        }

        return output
    }

    private static func codeBlock(_ rows: [VisualRow]) -> String {
        let origin = rows.map(\.left).min() ?? 0
        let pitch = median(rows.flatMap(\.boxes).filter { $0.text.count >= 4 }.map(\.estimatedCharWidth)) ?? 0.01
        return rows.map { row in
            let columns = min(128, Int(((row.left - origin) / max(0.00001, pitch)).rounded()))
            return String(repeating: " ", count: max(0, columns)) + row.text
        }.joined(separator: "\n")
    }

    private static func isField(_ text: String) -> Bool {
        guard let separator = text.prefix(19).firstIndex(where: { $0 == ":" || $0 == "：" }),
              separator != text.startIndex else { return false }
        let value = text[text.index(after: separator)...]
        return !value.isEmpty && !value.hasPrefix("//") && !text[..<separator].contains("/")
    }

    private static func groupIntoVisualRows(_ boxes: [LayoutBox]) -> [VisualRow] {
        guard boxes.isEmpty == false else { return [] }
        let sorted = boxes.sorted { ($0.midY, $0.left, $0.index) < ($1.midY, $1.left, $1.index) }
        var clusters: [[LayoutBox]] = []
        for box in sorted {
            var match: Int?
            for index in clusters.indices.reversed() {
                // A matching cluster can be at most 2.2 times the incoming height.
                if let first = clusters[index].first, box.midY - first.midY > 3 * max(box.height, 0.0001) { break }
                if belongsToSameVisualRow(box, cluster: clusters[index]) {
                    match = index
                    break
                }
            }
            if let match { clusters[match].append(box) }
            else { clusters.append([box]) }
        }

        let rows = clusters.map { cluster -> VisualRow in
            let ordered = cluster.sorted { lhs, rhs in
                (lhs.left, lhs.index) < (rhs.left, rhs.index)
            }
            let (joined, hasTabularGap) = joinSameRowFragments(ordered)
            let left = ordered.map(\.left).min() ?? 0
            let right = ordered.map(\.right).max() ?? 0
            let top = ordered.map(\.top).min() ?? 0
            let bottom = ordered.map(\.bottom).max() ?? 0
            return VisualRow(
                boxes: ordered,
                text: joined,
                left: left,
                right: right,
                top: top,
                bottom: bottom,
                hasTabularGap: hasTabularGap
            )
        }

        return rows.sorted { lhs, rhs in
            (lhs.top, lhs.left) < (rhs.top, rhs.left)
        }
    }

    private static func belongsToSameVisualRow(_ box: LayoutBox, cluster: [LayoutBox]) -> Bool {
        let clusterTop = cluster.map(\.top).min() ?? box.top
        let clusterBottom = cluster.map(\.bottom).max() ?? box.bottom
        let clusterHeight = max(0.0001, clusterBottom - clusterTop)
        let boxHeight = max(0.0001, box.height)
        let minHeight = min(clusterHeight, boxHeight)
        let maxHeight = max(clusterHeight, boxHeight)
        guard maxHeight / minHeight <= 2.2 else { return false }

        let overlap = min(box.bottom, clusterBottom) - max(box.top, clusterTop)
        if overlap >= minHeight * 0.45 {
            return true
        }
        let clusterMidY = (clusterTop + clusterBottom) * 0.5
        return abs(box.midY - clusterMidY) <= minHeight * 0.4
    }

    private static func joinSameRowFragments(_ boxes: [LayoutBox]) -> (text: String, hasTabularGap: Bool) {
        guard let first = boxes.first else { return ("", false) }
        var result = first.text
        var hasTabularGap = false

        for i in 1..<boxes.count {
            let prev = boxes[i - 1]
            let curr = boxes[i]
            let gap = curr.left - prev.right
            let avgCharW = max(0.004, (prev.estimatedCharWidth + curr.estimatedCharWidth) * 0.5)

            if gap > max(0.03, avgCharW * 3.0) {
                result += "  " + curr.text
                hasTabularGap = true
            } else {
                result = joinInlineText(result, curr.text, gap: gap, avgCharWidth: avgCharW)
            }
        }
        return (result, hasTabularGap)
    }

    private enum MergeDecision {
        case mergeInline
        case lineBreak
        case paragraphBreak
    }

    private static func mergeDecision(
        prev: VisualRow,
        curr: VisualRow,
        paragraphMaxRight: Double,
        blockWidth: Double,
        typicalLineGap: Double
    ) -> MergeDecision {
        let refHeight = max(0.0001, max(prev.height, curr.height))
        let minHeight = max(0.0001, min(prev.height, curr.height))
        let vGap = curr.top - prev.bottom

        // 1. Large vertical gap clearly indicates a new paragraph/section.
        let paragraphGapThreshold = max(refHeight * 0.95, typicalLineGap * 1.75 + refHeight * 0.15)
        if vGap > paragraphGapThreshold {
            return .paragraphBreak
        }
        if vGap < -refHeight * 0.35 {
            return .lineBreak
        }

        // 2. Significant font-size change (heading -> body, body -> caption).
        if refHeight / minHeight > 1.28 {
            return .paragraphBreak
        }

        // 3. Preserve tabular rows, list starts, and code-like lines.
        if prev.hasTabularGap || curr.hasTabularGap || isField(prev.text) || isField(curr.text) {
            return .lineBreak
        }
        if startsWithListMarker(curr.text) {
            return .lineBreak
        }
        if looksLikeCodeLine(prev.text) || looksLikeCodeLine(curr.text) {
            return .lineBreak
        }

        // 4. Horizontal margin alignment checks.
        let dxLeft = curr.left - prev.left
        let prevIsList = startsWithListMarker(prev.text)

        let marginCompatible: Bool
        if abs(dxLeft) <= max(0.025, blockWidth * 0.04) {
            // Left edges aligned.
            marginCompatible = true
        } else if prev.left > curr.left && (prev.left - curr.left) <= max(0.09, blockWidth * 0.14) {
            // First-line indented paragraph (e.g. 2-char CJK indent on prev, flush left on curr).
            marginCompatible = true
        } else if prevIsList && dxLeft > 0 && dxLeft <= max(0.08, blockWidth * 0.12) {
            // Wrapped continuation line of a bullet/numbered list item (hanging indent).
            marginCompatible = true
        } else if dxLeft > max(0.025, blockWidth * 0.04) {
            // New paragraph starting with a first-line indent (or centered/shifted block).
            return .paragraphBreak
        } else {
            marginCompatible = false
        }

        guard marginCompatible else { return .lineBreak }

        // 5. Avoid merging short stacked UI labels / menu items (e.g. "区域截图" / "全屏截图" or "General" / "Shortcuts").
        let prevUnits = visualCharUnits(of: prev.text)
        if prevUnits < 14 && !endsWithContinuationMark(prev.text) && !startsWithLowercaseLatin(curr.text) {
            return .lineBreak
        }

        // 6. Line fill ratio & punctuation check to avoid merging headings/short standalone lines.
        let referenceRight = max(paragraphMaxRight, prev.right)
        let referenceSpan = max(0.05, referenceRight - min(prev.left, curr.left))
        let rightDeficit = referenceRight - prev.right
        let endsSentence = endsWithSentencePunctuation(prev.text)

        if endsSentence && rightDeficit > referenceSpan * 0.14 {
            return .paragraphBreak
        }

        // A noticeably short previous line that doesn't reach the right margin is likely a title/label,
        // unless it clearly ends mid-clause with a continuation mark (comma, hyphen, open paren, etc.).
        if rightDeficit > referenceSpan * 0.30 && !endsWithContinuationMark(prev.text) {
            // Allow merging when prev is still substantial prose and curr starts lowercase (clear wrap).
            if !(prev.width >= referenceSpan * 0.55 && startsWithLowercaseLatin(curr.text)) {
                return .lineBreak
            }
        }

        return .mergeInline
    }

    // MARK: - Language-Aware Joining & Heuristics

    private static func joinInlineText(_ left: String, _ right: String, gap: Double, avgCharWidth: Double) -> String {
        guard let lastScalar = left.unicodeScalars.last,
              let firstScalar = right.unicodeScalars.first else {
            return left + right
        }

        if gap <= avgCharWidth * 0.65 && (left.hasSuffix("@") || right.hasPrefix("@") ||
            left.hasSuffix(".") && left.contains("@") || left.contains("://")) {
            return left + right
        }
        if isNoSpaceAfterScalar(lastScalar) || isNoSpaceBeforeScalar(firstScalar) {
            return left + right
        }

        let leftWide = isWideScalar(lastScalar)
        let rightWide = isWideScalar(firstScalar)
        if leftWide && rightWide {
            return gap > avgCharWidth * 0.9 ? "\(left) \(right)" : left + right
        }
        if leftWide != rightWide {
            return gap > avgCharWidth * 0.25 ? "\(left) \(right)" : left + right
        }
        return "\(left) \(right)"
    }

    private static func joinAcrossWrappedLines(_ output: inout String, previous left: String, next right: String) {
        let token = left.split(whereSeparator: { $0.isWhitespace }).last ?? ""
        if token.contains("://") || token.hasPrefix("www.") || token.contains("@") {
            // A complete address may be followed by ordinary wrapped prose.
            let continues = token.last.map { "/-_.@?&=#%".contains($0) } == true
                || right.first.map { "/?#&".contains($0) } == true
            if continues {
                output += right
                return
            }
        }
        if left.hasSuffix("\u{00AD}") { output.removeLast(); output += right; return }
        // Preserve compound words and short prefixes. Join ordinary long English
        // syllable breaks only when neither side looks like part of an identifier.
        if left.hasSuffix("-"),
           let secondLast = left.dropLast().unicodeScalars.last,
           CharacterSet.letters.contains(secondLast),
           secondLast.isASCII,
           let first = right.unicodeScalars.first,
           CharacterSet.lowercaseLetters.contains(first),
           first.isASCII {
            let stem = token.dropLast()
            let continuation = right.prefix(while: { $0.isLetter })
            if stem.count < 5 || continuation.count < 5 || !stem.allSatisfy({ $0.isLetter }) {
                output += right; return
            }
            output.removeLast(); output += right; return
        }

        guard let lastScalar = left.unicodeScalars.last,
              let firstScalar = right.unicodeScalars.first else {
            output += right; return
        }

        if isNoSpaceAfterScalar(lastScalar) || isNoSpaceBeforeScalar(firstScalar) {
            output += right; return
        }

        if isWideScalar(lastScalar) && isWideScalar(firstScalar) {
            output += right; return
        }

        output += " " + right
    }

    private static func isWideScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2EFF, // CJK Radicals Supplement
             0x3000...0x303F, // CJK Symbols and Punctuation
             0x3040...0x30FF, // Hiragana & Katakana
             0x3100...0x312F, // Bopomofo
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Fullwidth Forms
            return true
        default:
            return false
        }
    }

    private static func isNoSpaceAfterScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar {
        case "(", "[", "{", "/", "“", "‘", "（", "【", "《", "「", "『", "、", "，", "。", "：", "；", "！", "？":
            return true
        default:
            return false
        }
    }

    private static func isNoSpaceBeforeScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar {
        case ",", ".", ";", ":", "!", "?", ")", "]", "}", "”", "’", "）", "】", "》", "」", "』", "、", "，", "。", "：", "；", "！", "？":
            return true
        default:
            return false
        }
    }

    private static func endsWithSentencePunctuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        if ".!?。！？：:".contains(last) {
            return true
        }
        if "\"'”’」』）】)".contains(last), let before = trimmed.dropLast().last {
            return ".!?。！？".contains(before)
        }
        return false
    }

    private static func endsWithContinuationMark(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return ",;，、；-—–/([（【".contains(last)
    }

    private static func startsWithLowercaseLatin(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return first.isASCII && CharacterSet.lowercaseLetters.contains(first)
    }

    private static func startsWithListMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return false }

        if "•·◦▪▫▸▹►✓✔☐☑□■①②③④⑤⑥⑦⑧⑨⑩".contains(first) {
            return true
        }
        if (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ")
            || trimmed.hasPrefix("– ") || trimmed.hasPrefix("— ")) {
            return true
        }
        // Numbered list: "1. ", "1) ", "1、", "(1) "
        if trimmed.range(of: #"^(\(?\d{1,3}(?:\.(?!\d)|[\)、])\s*|[一二三四五六七八九十]+[、\.])"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func visualCharUnits(of text: String) -> Double {
        var units = 0.0
        for scalar in text.unicodeScalars {
            units += isWideScalar(scalar) ? 1.6 : 1.0
        }
        return units
    }

    private static func looksLikeCodeLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty == false else { return false }

        let strictPrefixes = [
            "$ ", "//", "/*", "*/", "#include",
            "func ", "struct ", "protocol ", "extension ",
            "const ", "def ", "curl ", "git ", "swift "
        ]
        if strictPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        if trimmed.hasSuffix("{") || trimmed.hasSuffix("}") || trimmed.hasSuffix(";") {
            return true
        }
        if trimmed.range(of: #"^import\s+[A-Za-z_][A-Za-z0-9_.]*$"#, options: .regularExpression) != nil {
            return true
        }
        let contextualKeywords = [
            "let ", "var ", "if ", "else ", "for ", "while ",
            "switch ", "case ", "guard ", "return ", "class ", "enum ", "export "
        ]
        if contextualKeywords.contains(where: { trimmed.hasPrefix($0) }) {
            let hasCodeSyntax = trimmed.contains("=") || trimmed.contains("(") || trimmed.contains(")")
                || trimmed.contains("{") || trimmed.contains("}") || trimmed.contains("[")
                || trimmed.contains("->") || trimmed.contains("::") || trimmed.hasSuffix(":")
            if hasCodeSyntax {
                return true
            }
        }
        return false
    }

    private static func median(_ values: [Double]) -> Double? {
        guard values.isEmpty == false else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }
}
