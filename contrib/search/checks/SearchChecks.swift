@testable import MCSearch
import Foundation
import Testing

enum SearchChecks {
    // MARK: TextSearch

    @Test static func checkTerms() {
        precondition(TextSearch.terms("Where is the deploy notes?") == ["deploy", "notes"])
        precondition(TextSearch.terms("  ") == [])
        precondition(TextSearch.terms("a an the") == [])
        precondition(TextSearch.terms("Deploy DEPLOY deploy") == ["deploy"])
        precondition(TextSearch.terms("mcmonad.state v4") == ["mcmonad.state", "v4"])
        precondition(TextSearch.excerpt("  a\n\n b\tc  ", limit: 100) == "a b c")
        precondition(TextSearch.excerpt("abcdef", limit: 3) == "abc…")
        precondition(TextSearch.excerpt("abc", limit: 0) == "")
        let terminal = "Ghostty " + String(repeating: "diff code ", count: 300) + " HMRC tax filing system in Rust"
        let evidence = TextSearch.excerpt(terminal, limit: 160, terms: ["claude", "hmrc", "thingie"])
        precondition(evidence.hasPrefix("Ghostty ") && evidence.contains("HMRC tax filing"), evidence)
        precondition(evidence.count <= 161)
    }

    @Test static func checkHits() {
        let text = "first line here\nrestored 35 window(s); 3 pending\nlast line"
        let lower = text.lowercased()
        let hit = TextSearch.hit(terms: ["pending", "restored"], in: text, lower: lower)!
        precondition(hit.snippet == "restored 35 window(s); 3 pending", hit.snippet)
        precondition(hit.ranges == [NSRange(location: 0, length: 8), NSRange(location: 25, length: 7)],
                     "\(hit.ranges)")
        // Every term must be present somewhere, not just the first.
        precondition(TextSearch.hit(terms: ["restored", "absent"], in: text, lower: lower) == nil)
        // Case-insensitive, and an empty term list finds nothing.
        precondition(TextSearch.hit(terms: ["RESTORED"], in: text, lower: lower) != nil)
        precondition(TextSearch.hit(terms: [], in: text, lower: lower) == nil)
        // A long line is clipped around the hit with ellipses on both sides.
        let long = String(repeating: "x", count: 200) + " needle " + String(repeating: "y", count: 200)
        let clipped = TextSearch.hit(terms: ["needle"], in: long, lower: long.lowercased(), context: 10)!
        precondition(clipped.snippet == "…xxxxxxxxx needle yyyyyyyyy…", clipped.snippet)
        precondition(clipped.ranges == [NSRange(location: 11, length: 6)], "\(clipped.ranges)")
    }

    @Test static func checkRanges() {
        let r = TextSearch.ranges(of: ["deploy", "deployment"], in: "Deploy the deployment; deploy again")
        precondition(r == [NSRange(location: 0, length: 6), NSRange(location: 11, length: 10),
                           NSRange(location: 23, length: 6)], "\(r)")
        precondition(TextSearch.ranges(of: [], in: "anything") == [])
        precondition(TextSearch.ranges(of: ["zzz"], in: "anything") == [])
    }

    @Test static func checkReadingOrder() {
        // Vision boxes: bottom-left origin. Two lines, second line's words out of order.
        let obs: [(CGRect, String)] = [
            (CGRect(x: 0.5, y: 0.10, width: 0.2, height: 0.05), "world"),
            (CGRect(x: 0.0, y: 0.80, width: 0.2, height: 0.05), "Top"),
            (CGRect(x: 0.1, y: 0.11, width: 0.2, height: 0.05), "hello"),
        ]
        precondition(TextSearch.readingOrder(obs) == ["Top", "hello world"], "\(TextSearch.readingOrder(obs))")
        precondition(TextSearch.readingOrder([]) == [])
    }
}
