import Foundation

/// A fuzzy subsequence match: higher scores are better, and `ranges` marks
/// the matched character positions in the candidate for highlighting.
public struct FuzzyMatch: Equatable, Sendable {
    public var score: Int
    public var ranges: [Range<Int>]

    public init(score: Int, ranges: [Range<Int>]) {
        self.score = score
        self.ranges = ranges
    }
}

/// Pure subsequence matcher for palette-style filtering.
///
/// Scoring favors prefix matches, word/camel-boundary starts, and consecutive
/// runs; scattered matches pay a gap penalty. Case-insensitive and
/// diacritic-folded; CJK text matches as plain substrings of characters.
public enum FuzzyMatcher {
    private static let maximumCandidateLength = 256

    public static func match(query: String, candidate: String) -> FuzzyMatch? {
        let queryChars = fold(query)
        guard !queryChars.isEmpty else { return FuzzyMatch(score: 0, ranges: []) }
        var candidateChars = fold(candidate)
        if candidateChars.count > maximumCandidateLength {
            candidateChars = Array(candidateChars.prefix(maximumCandidateLength))
        }
        guard queryChars.count <= candidateChars.count else { return nil }

        var positions: [Int] = []
        positions.reserveCapacity(queryChars.count)
        var score = 0
        var searchIndex = 0
        var previousMatch = -2

        for queryChar in queryChars {
            var found = -1
            var index = searchIndex
            while index < candidateChars.count {
                if candidateChars[index] == queryChar {
                    found = index
                    break
                }
                index += 1
            }
            guard found >= 0 else { return nil }

            var charScore = 10
            if found == 0 {
                charScore += 20
            } else if isBoundary(candidateChars, at: found) {
                charScore += 12
            }
            if found == previousMatch + 1 {
                charScore += 15
            } else if previousMatch >= 0 {
                charScore -= min(8, found - previousMatch - 1)
            }
            score += charScore
            positions.append(found)
            previousMatch = found
            searchIndex = found + 1
        }

        // Shorter candidates that consume more of their length rank higher.
        score += max(0, 12 - (candidateChars.count - queryChars.count) / 4)
        return FuzzyMatch(score: score, ranges: coalesce(positions))
    }

    private static func fold(_ value: String) -> [Character] {
        Array(value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
    }

    private static func isBoundary(_ chars: [Character], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = chars[index - 1]
        if previous == " " || previous == "-" || previous == "_" || previous == "."
            || previous == "/" || previous == ":" || previous == "@" {
            return true
        }
        // Folded input is lowercase, so camel boundaries only survive in the
        // raw candidate; treat digit/letter transitions as boundaries instead.
        let current = chars[index]
        if previous.isNumber != current.isNumber { return true }
        return false
    }

    private static func coalesce(_ positions: [Int]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for position in positions {
            if let last = ranges.last, last.upperBound == position {
                ranges[ranges.count - 1] = last.lowerBound..<(position + 1)
            } else {
                ranges.append(position..<(position + 1))
            }
        }
        return ranges
    }
}

/// Combines fuzzy score, use recency, and category priority into a stable
/// palette ordering.
public enum PaletteRanker {
    public static func rank(
        score: Int,
        lastUsed: Date?,
        useCount: Int,
        categoryPriority: Int,
        now: Date = .now
    ) -> Int {
        var value = score * 10 + categoryPriority
        if let lastUsed {
            let age = now.timeIntervalSince(lastUsed)
            if age < 300 { value += 60 } else if age < 3_600 { value += 40 }
            else if age < 86_400 { value += 25 } else if age < 604_800 { value += 10 }
        }
        value += min(30, useCount * 3)
        return value
    }
}
