import Foundation
import CoreGraphics

/// Pure text helpers shared by the screen index, the launcher's window
/// search and the "where is" flow. Foundation only, so the Nix checkPhase
/// can compile and exercise them without AppKit or Vision.
package enum TextSearch {

    // MARK: - Query terms

    /// Words too common to locate anything on their own.
    static let stopwords: Set<String> = [
        "a", "an", "the", "is", "are", "was", "were", "be", "my", "our", "of",
        "to", "in", "on", "at", "it", "that", "this", "where", "for", "and",
        "or", "with", "i", "s", "did", "do", "put", "thing", "stuff",
    ]

    /// The words of a query worth matching: lowercased, two or more
    /// characters, punctuation trimmed, stopwords dropped. Preserves order and
    /// removes duplicates so highlight passes stay cheap.
    package static func terms(_ query: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" && $0 != "." }) {
            let word = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
            guard word.count >= 2, !stopwords.contains(word), !seen.contains(word) else { continue }
            seen.insert(word)
            out.append(word)
        }
        return out
    }

    // MARK: - Full-text hits

    /// One window's text matched a query: a short excerpt around the first
    /// term, with the UTF-16 ranges of every term inside that excerpt, ready
    /// for an attributed string.
    package struct Hit: Equatable {
        package let snippet: String
        package let ranges: [NSRange]
    }

    /// A hit when every term occurs somewhere in `text` (case-insensitive
    /// substring). `lower` is `text.lowercased()`, precomputed by the owner
    /// because it is the expensive part and the index keeps it. Returns nil
    /// when any term is absent, and nil for an empty term list: a query with
    /// nothing to look for has not found anything.
    package static func hit(terms: [String], in text: String, lower: String, context: Int = 56) -> Hit? {
        guard !terms.isEmpty else { return nil }
        for term in terms where !lower.contains(term.lowercased()) { return nil }
        let ns = text as NSString
        let first = ns.range(of: terms[0], options: [.caseInsensitive, .diacriticInsensitive])
        guard first.location != NSNotFound else { return nil }
        // The line the first term sits on, clamped to `context` UTF-16 units
        // either side of it so a long terminal line does not swallow the row.
        var line = ns.lineRange(for: first)
        let trimmedEnd = ns.rangeOfCharacter(from: .newlines, options: [], range: line)
        if trimmedEnd.location != NSNotFound {
            line = NSRange(location: line.location, length: trimmedEnd.location - line.location)
        }
        let start = max(line.location, first.location - context)
        let end = min(NSMaxRange(line), NSMaxRange(first) + context)
        let window = NSRange(location: start, length: max(0, end - start))
        var snippet = ns.substring(with: window).trimmingCharacters(in: .whitespaces)
        if start > line.location { snippet = "…" + snippet }
        if end < NSMaxRange(line) { snippet += "…" }
        return Hit(snippet: snippet, ranges: ranges(of: terms, in: snippet))
    }

    /// Every occurrence of every term in `text`, as UTF-16 ranges, sorted and
    /// merged so overlapping terms ("deploy", "deployment") highlight once.
    package static func ranges(of terms: [String], in text: String) -> [NSRange] {
        let ns = text as NSString
        var found: [NSRange] = []
        for term in terms where !term.isEmpty {
            var cursor = NSRange(location: 0, length: ns.length)
            while cursor.length > 0 {
                let r = ns.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: cursor)
                guard r.location != NSNotFound, r.length > 0 else { break }
                found.append(r)
                let next = NSMaxRange(r)
                cursor = NSRange(location: next, length: ns.length - next)
            }
        }
        found.sort { $0.location != $1.location ? $0.location < $1.location : $0.length > $1.length }
        var merged: [NSRange] = []
        for r in found {
            if let last = merged.last, r.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, r)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    // MARK: - Vision output

    /// Group items into reading-order rows: items whose vertical centres fall
    /// within half a line height of a row's first item join that row, left to
    /// right; rows run in ascending `midY` order. Ported from understudy's
    /// `Sight.ordered`.
    package static func readingOrder<Item, Axis: SignedNumeric & Comparable, X: Comparable>(
        _ items: [Item], midY: (Item) -> Axis, height: (Item) -> Axis,
        minX: (Item) -> X, text: (Item) -> String
    ) -> [String] {
        var rows: [[Item]] = []
        for item in items.sorted(by: { midY($0) < midY($1) }) {
            if let first = rows.last?.first,
               abs(midY(first) - midY(item)) * 2 < min(height(first), height(item)) {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows.map { $0.sorted { minX($0) < minX($1) }.map(text).joined(separator: " ") }
    }

    /// Vision's normalised bottom-left-origin boxes in reading order.
    package static func readingOrder(_ observations: [(CGRect, String)]) -> [String] {
        readingOrder(observations, midY: { -$0.0.midY }, height: { $0.0.height }, minX: { $0.0.minX }, text: { $0.1 })
    }

    // MARK: - Excerpts

    /// Whitespace-collapsed, length-capped text for the "where is" manifold.
    /// A cap of zero or less yields an empty string.
    package static func excerpt(_ text: String, limit: Int, terms: [String] = []) -> String {
        guard limit > 0 else { return "" }
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        if collapsed.count <= limit { return collapsed }
        // Keep the window header and evidence near a query word, even
        // when a long terminal diff pushed it beyond the prefix budget.
        let ns = collapsed as NSString
        let hits = terms.map { ns.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }
            .filter { $0.location != NSNotFound }
        if let hit = hits.min(by: { $0.location < $1.location }), hit.location >= limit / 2 {
            let head = String(collapsed.prefix(limit / 2))
            let remaining = limit - head.count - 3
            if remaining > 0 {
                let start = max(0, hit.location - remaining / 3)
                let tail = ns.substring(from: start)
                return head + " … " + String(tail.prefix(remaining)) + "…"
            }
        }
        return String(collapsed.prefix(limit)) + "…"
    }
}
