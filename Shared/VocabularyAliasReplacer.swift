import Foundation

/// Deterministic local mishearing-to-term replacer applied before LLM cleanup and directly
/// on real-time streaming / ASR-only outputs.
///
/// Protects technical spans (code blocks, inline code, URLs, emails, paths) and already-correct
/// target terms so one alias never corrupts another configured term.
public enum VocabularyAliasReplacer {
    private static let protectedSpanRegex: NSRegularExpression? = {
        let pattern =
            "(?:" +
            "```[\\s\\S]*?```" +
            "|`[^`\\n]+`" +
            "|https?://[^\\s\\p{Han}，。！？；：（）【】「」《》]+" +
            "|[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}" +
            "|(?:[A-Za-z0-9_.\\-]+/)+[A-Za-z0-9_.\\-]+" +
            ")"
        return try? NSRegularExpression(pattern: pattern, options: [])
    }()

    public static func apply(_ text: String, mappings: [VocabularyMapping]) -> String {
        guard !text.isEmpty, !mappings.isEmpty else { return text }

        // Longest wrong phrase first; skip degenerate pairs.
        var seenWrong = Set<String>()
        let rules = mappings
            .compactMap { mapping -> VocabularyMapping? in
                let wrong = mapping.wrong.trimmingCharacters(in: .whitespacesAndNewlines)
                let right = mapping.right.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !wrong.isEmpty, !right.isEmpty, wrong != right else { return nil }
                return VocabularyMapping(wrong: wrong, right: right)
            }
            .sorted { lhs, rhs in
                if lhs.wrong.count != rhs.wrong.count { return lhs.wrong.count > rhs.wrong.count }
                return lhs.wrong < rhs.wrong
            }
            .filter { rule in
                seenWrong.insert(rule.wrong.lowercased()).inserted
            }

        guard !rules.isEmpty else { return text }

        let nsText = text as NSString
        let fullLength = nsText.length
        var protected = protectedRanges(in: text, nsText: nsText, rules: rules)

        struct Replacement {
            let range: NSRange
            let value: String
        }
        var planned: [Replacement] = []

        for rule in rules {
            let asciiStartsWord = rule.wrong.unicodeScalars.first.map(isASCIIWordScalar) ?? false
            let asciiEndsWord = rule.wrong.unicodeScalars.last.map(isASCIIWordScalar) ?? false
            let options: NSString.CompareOptions = containsASCIIAlpha(rule.wrong) ? [.caseInsensitive] : []

            var searchLocation = 0
            while searchLocation < fullLength {
                let searchRange = NSRange(location: searchLocation, length: fullLength - searchLocation)
                let found = nsText.range(of: rule.wrong, options: options, range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                searchLocation = found.location + found.length

                if overlapsAny(found, in: protected) {
                    continue
                }
                if asciiStartsWord && found.location > 0 {
                    let prevUnit = nsText.character(at: found.location - 1)
                    if let prevScalar = UnicodeScalar(prevUnit), isASCIIWordScalar(prevScalar) {
                        continue
                    }
                }
                if asciiEndsWord && (found.location + found.length) < fullLength {
                    let nextUnit = nsText.character(at: found.location + found.length)
                    if let nextScalar = UnicodeScalar(nextUnit), isASCIIWordScalar(nextScalar) {
                        continue
                    }
                }

                planned.append(Replacement(range: found, value: rule.right))
                protected.append(found)
            }
        }

        guard !planned.isEmpty else { return text }
        planned.sort { $0.range.location > $1.range.location }
        let mutable = NSMutableString(string: text)
        for item in planned {
            mutable.replaceCharacters(in: item.range, with: item.value)
        }
        return mutable as String
    }

    private static func protectedRanges(
        in text: String,
        nsText: NSString,
        rules: [VocabularyMapping]
    ) -> [NSRange] {
        var ranges: [NSRange] = []
        let fullRange = NSRange(location: 0, length: nsText.length)
        if let regex = protectedSpanRegex {
            for match in regex.matches(in: text, options: [], range: fullRange) {
                if match.range.length > 0 {
                    ranges.append(match.range)
                }
            }
        }

        // Preserve already-correct target terms (longest first) so another shorter alias cannot mangle them.
        var seenRight = Set<String>()
        let targets = rules.map(\.right)
            .sorted { $0.count > $1.count }
            .filter { seenRight.insert($0).inserted }

        for target in targets {
            let asciiStarts = target.unicodeScalars.first.map(isASCIIWordScalar) ?? false
            let asciiEnds = target.unicodeScalars.last.map(isASCIIWordScalar) ?? false
            var loc = 0
            while loc < nsText.length {
                let found = nsText.range(of: target, options: [], range: NSRange(location: loc, length: nsText.length - loc))
                guard found.location != NSNotFound, found.length > 0 else { break }
                loc = found.location + found.length
                if asciiStarts && found.location > 0,
                   let prev = UnicodeScalar(nsText.character(at: found.location - 1)),
                   isASCIIWordScalar(prev) {
                    continue
                }
                if asciiEnds && (found.location + found.length) < nsText.length,
                   let next = UnicodeScalar(nsText.character(at: found.location + found.length)),
                   isASCIIWordScalar(next) {
                    continue
                }
                ranges.append(found)
            }
        }
        return ranges
    }

    private static func overlapsAny(_ candidate: NSRange, in ranges: [NSRange]) -> Bool {
        let candEnd = candidate.location + candidate.length
        for r in ranges {
            let rEnd = r.location + r.length
            if candidate.location < rEnd && r.location < candEnd {
                return true
            }
        }
        return false
    }

    private static func isASCIIWordScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x30...0x39).contains(v)
            || (0x41...0x5A).contains(v)
            || (0x61...0x7A).contains(v)
            || v == 0x5F
    }

    private static func containsASCIIAlpha(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
        }
    }
}
