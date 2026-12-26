import Foundation

/// One network request can carry several short rows. Keep their indices so
/// layout never depends on finding a (possibly repeated) string in the image.
public struct TranslationBatch: Sendable {
    public struct Pair: Sendable, Equatable {
        public let source: String
        public let translation: String
        public let row: Int?
    }

    public let text: String
    public let separator: String
    private let firstRow: Int
    private let rowCount: Int

    public static func split(_ source: String, limit: Int = 1600) -> [Self] {
        precondition(limit > 0)
        var batches: [Self] = []
        var pending = "", gap = "", prefix = ""
        var count = 0, first = 0, size = 0, row = 0
        func flush() {
            guard !pending.isEmpty else { return }
            batches.append(Self(text: pending, separator: prefix, firstRow: first, rowCount: count))
            pending = ""
            count = 0
            size = 0
        }

        for line in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard line.contains(where: { !$0.isWhitespace }) else {
                if row > 0 { gap += "\n" }
                continue
            }
            let length = line.count
            if size + gap.count + length > limit || count >= 24 { flush() }
            if length > limit {
                var rest = line
                while !rest.isEmpty {
                    let window = rest.prefix(limit)
                    var cut = window.endIndex
                    if cut < rest.endIndex {
                        let tail = window.dropFirst(limit / 2)
                        if let end = tail.lastIndex(where: { "。！？!?；;".contains($0) }) ??
                            tail.lastIndex(where: { $0.isWhitespace }) {
                            cut = rest.index(after: end)
                        }
                    }
                    let part = rest[..<cut]
                    rest = rest[cut...]
                    if part.contains(where: { !$0.isWhitespace }) {
                        batches.append(Self(text: String(part), separator: gap, firstRow: row, rowCount: 1))
                        gap = part.last?.isWhitespace == true ? " " : ""
                    }
                }
            } else {
                if pending.isEmpty {
                    first = row
                    prefix = gap
                } else {
                    pending += gap
                    size += gap.count
                }
                pending += line
                size += length
                count += 1
            }
            row += 1
            gap = "\n"
        }
        flush()
        return batches
    }

    /// A model may combine lines. Keep the whole block together in that case
    /// instead of placing a translation over the wrong row.
    public func pairs(for translation: String) -> [Pair] {
        let target = translation.split(whereSeparator: \.isNewline).filter { $0.contains { !$0.isWhitespace } }
        guard target.count == rowCount else {
            return [Pair(source: text, translation: translation, row: rowCount == 1 ? firstRow : nil)]
        }
        let source = text.split(whereSeparator: \.isNewline).filter { $0.contains { !$0.isWhitespace } }
        return zip(source, target).enumerated().map { i, pair in
            Pair(source: String(pair.0), translation: String(pair.1), row: firstRow + i)
        }
    }
}
