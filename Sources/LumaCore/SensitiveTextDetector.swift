import Foundation

public struct SensitiveTextMatch: Sendable, Hashable {
    public let range: Range<String.Index>
    public let utf16Range: NSRange
    public let category: SensitiveCategory
    public let matchedText: String

    public init(range: Range<String.Index>, category: SensitiveCategory, matchedText: String, utf16Range: NSRange? = nil) {
        self.range = range
        self.category = category
        self.matchedText = matchedText
        self.utf16Range = utf16Range ?? NSRange(range, in: matchedText)
    }
}

/// Offline, deterministic matching for common secrets and personal information.
public struct SensitiveTextDetector: Sendable {
    public init() {}

    public func detect(in text: String) -> [SensitiveTextMatch] {
        guard text.isEmpty == false else { return [] }
        var candidates: [(NSRange, SensitiveCategory)] = []
        func add(_ pattern: String, _ category: SensitiveCategory, captureGroup: Int = 0, validator: ((String) -> Bool)? = nil) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            regex.enumerateMatches(in: text, range: range) { result, _, _ in
                guard let result, result.numberOfRanges > captureGroup else { return }
                let matchRange = result.range(at: captureGroup)
                guard matchRange.location != NSNotFound, let valueRange = Range(matchRange, in: text) else { return }
                let value = String(text[valueRange])
                if validator?(value) ?? true { candidates.append((matchRange, category)) }
            }
        }

        add(#"(?<![0-9])(?:\+?86[ -]?)?1[3-9][0-9]{9}(?![0-9])"#, .phone)
        add(#"(?i)(?<![A-Z0-9._%+-])[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}(?![A-Z0-9.-])"#, .email)
        add(#"(?<![0-9])[1-9][0-9]{5}(?:18|19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9Xx](?![0-9])"#, .identityCard)
        add(#"(?<![0-9])[0-9][0-9 -]{14,23}[0-9](?![0-9])"#, .bankCard, validator: { value in
            let digits = value.filter(\.isNumber)
            guard (16...19).contains(digits.count) else { return false }
            var sum = 0
            var doubleDigit = false
            for digit in digits.reversed().compactMap({ $0.wholeNumberValue }) {
                var n = digit
                if doubleDigit { n *= 2; if n > 9 { n -= 9 } }
                sum += n
                doubleDigit.toggle()
            }
            return sum % 10 == 0
        })
        add(#"(?<![0-9])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])"#, .ipAddress, validator: { value in
            value.split(separator: ".").count == 4 && value.split(separator: ".").allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
        })

        let tokenPatterns = [
            #"\bsk-proj-[A-Za-z0-9_-]{16,}\b"#, #"\bsk-[A-Za-z0-9_-]{16,}\b"#,
            #"\bghp_[A-Za-z0-9]{20,}\b"#, #"\bgho_[A-Za-z0-9]{20,}\b"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#, #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bAIza[0-9A-Za-z_-]{20,}\b"#, #"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"#,
            #"\bBearer[ \t]+[A-Za-z0-9._~+/=-]{12,}"#
        ]
        tokenPatterns.forEach { add($0, .apiKeyToken) }
        add(#"(?i)(?<![?&])\b(?:password|passwd|pwd|secret|token|api[_-]?key)\s*[:=]\s*[\"']?([^\s,;\"']{3,})"#, .passwordValue, captureGroup: 1)
        add(#"(?i)(?:[?&](?:token|key|secret|auth|sig)=)([^&#\s]+)"#, .urlSensitiveParameter, captureGroup: 1)

        // Keep the highest confidence, left-most interval when patterns overlap.
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.0.location != rhs.0.location { return lhs.0.location < rhs.0.location }
            return lhs.0.length > rhs.0.length
        }
        var accepted: [(NSRange, SensitiveCategory)] = []
        for candidate in sorted {
            guard accepted.allSatisfy({ NSIntersectionRange($0.0, candidate.0).length == 0 }) else { continue }
            accepted.append(candidate)
        }
        return accepted.sorted { $0.0.location < $1.0.location }.compactMap { nsRange, category in
            guard let range = Range(nsRange, in: text) else { return nil }
            return SensitiveTextMatch(range: range, category: category, matchedText: String(text[range]), utf16Range: nsRange)
        }
    }
}
