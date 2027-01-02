import Foundation

/// Order-preserving subsequence fuzzy matcher, shared by the Spotlight
/// launcher's app/command/window filtering. Extracted from the original
/// window-search controller so the launcher index and the panel rank the
/// same way.
package enum FuzzyMatch {
    /// Returns nil when `query` is not a subsequence of `haystack`;
    /// otherwise a score rewarding contiguous runs and earlier matches.
    /// Both arguments are expected to be lowercased by the caller.
    package static func score(query: String, in haystack: String) -> Int? {
        var characters = haystack.enumerated().makeIterator()
        var score = 0
        var streak = 0
        for wanted in query {
            while true {
                guard let (offset, candidate) = characters.next() else { return nil }
                if candidate == wanted {
                    streak += 1
                    score += 10 + streak * 5 + max(0, 20 - (offset + 1))
                    break
                }
                streak = 0
            }
        }
        return score
    }
}
