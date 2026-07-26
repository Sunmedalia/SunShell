import Foundation
import Testing
@testable import TaskShellCore

@Test func fuzzyMatcherOrdersPrefixAboveBoundaryAboveScattered() throws {
    let prefix = try #require(FuzzyMatcher.match(query: "con", candidate: "connect server"))
    let boundary = try #require(FuzzyMatcher.match(query: "con", candidate: "open connections"))
    let scattered = try #require(FuzzyMatcher.match(query: "con", candidate: "clone repository now"))

    #expect(prefix.score > boundary.score)
    #expect(boundary.score > scattered.score)
}

@Test func fuzzyMatcherRequiresAllQueryCharactersInOrder() {
    #expect(FuzzyMatcher.match(query: "xyz", candidate: "connect") == nil)
    #expect(FuzzyMatcher.match(query: "ba", candidate: "ab") == nil)
    #expect(FuzzyMatcher.match(query: "ab", candidate: "a") == nil)
}

@Test func fuzzyMatcherIsCaseAndDiacriticInsensitive() throws {
    let upper = try #require(FuzzyMatcher.match(query: "SSH", candidate: "ssh keys"))
    #expect(!upper.ranges.isEmpty)
    let folded = try #require(FuzzyMatcher.match(query: "resume", candidate: "Résumé"))
    #expect(folded.score > 0)
}

@Test func fuzzyMatcherMatchesCJKSubstrings() throws {
    let match = try #require(FuzzyMatcher.match(query: "工作", candidate: "打开工作区"))
    #expect(match.ranges == [2..<4])
}

@Test func fuzzyMatcherEmptyQueryMatchesEverythingNeutrally() throws {
    let match = try #require(FuzzyMatcher.match(query: "", candidate: "anything"))
    #expect(match.score == 0)
    #expect(match.ranges.isEmpty)
}

@Test func fuzzyMatcherCoalescesConsecutiveRanges() throws {
    let match = try #require(FuzzyMatcher.match(query: "conn", candidate: "connect"))
    #expect(match.ranges == [0..<4])
}

@Test func paletteRankerBoostsRecentAndFrequentUse() {
    let now = Date()
    let cold = PaletteRanker.rank(score: 50, lastUsed: nil, useCount: 0, categoryPriority: 0, now: now)
    let recent = PaletteRanker.rank(
        score: 50, lastUsed: now.addingTimeInterval(-60), useCount: 1, categoryPriority: 0, now: now
    )
    let frequent = PaletteRanker.rank(
        score: 50, lastUsed: now.addingTimeInterval(-60), useCount: 20, categoryPriority: 0, now: now
    )
    #expect(recent > cold)
    #expect(frequent > recent)

    // Determinism: same inputs, same output.
    #expect(cold == PaletteRanker.rank(score: 50, lastUsed: nil, useCount: 0, categoryPriority: 0, now: now))
}
