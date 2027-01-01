import Foundation

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// What every window said over the last day: each distinct line of text read
/// off it and each title it had, with when it was first and last seen, and
/// the minutes the user worked in it. Kept in this process's memory only,
/// like everything read off the framebuffer: never written, logged or sent
/// to the brain. Turning the index off empties it; a restart forgets it.
///
/// The screen is read rarely, so this is a set of snippets, not a record:
/// "where is" is told so, and reconstructs from them.
struct TextHistory: Sendable {
    /// How long a line is remembered after it was last seen.
    static let keep: TimeInterval = 24 * 3600
    static let maxLinesPerWindow = 3_000
    static let maxLines = 50_000
    /// Rows with fewer letters or digits than this are noise to a search
    /// (a prompt sign, a line number, a lone icon read as a glyph).
    static let minAlphanumerics = 3

    enum Kind: Hashable, Sendable {
        case screen
        case title
    }

    fileprivate struct Slot: Hashable, Sendable {
        let kind: Kind
        let key: String
    }

    struct Sighting: Equatable, Sendable {
        let kind: Kind
        let text: String
        /// `TextHistory.key(text)`: what two readings of one line share.
        let key: String
        let firstSeen: Date
        var lastSeen: Date
        /// When it was first recorded among all sightings; neighbours in
        /// this order were read together.
        let order: Int
        fileprivate var slot: Slot { Slot(kind: kind, key: key) }
    }

    struct Window: Sendable {
        let pid: Int32
        var app: String
        var title: String
        var tag: String?
        var closedAt: Date?
        fileprivate var lines: [Slot: Sighting] = [:]
        var sightings: [Sighting] { lines.values.sorted { $0.order < $1.order } }
        /// Minutes (since the epoch) in which the user gave intense input
        /// while this window was focused.
        var activeMinutes: Set<Int> = []
        var lastInput: Date?

        fileprivate mutating func see(_ kind: Kind, _ text: String, replacing shorter: [String] = [],
                                      at date: Date, order: inout Int) {
            guard meaningful(text) else { return }
            let slot = Slot(kind: kind, key: key(text))
            if let seen = lines[slot] {
                lines[slot]?.lastSeen = max(date, seen.lastSeen)
                return
            }
            // A typed suffix replaces its prefix in the original reading order.
            let prefix = shorter.first { $0 != slot.key && slot.key.hasPrefix($0) }
            let old = prefix.flatMap { lines.removeValue(forKey: Slot(kind: kind, key: $0)) }
            if old == nil { order += 1 }
            lines[slot] = Sighting(kind: kind, text: text, key: slot.key, firstSeen: old?.firstSeen ?? date,
                                   lastSeen: max(date, old?.lastSeen ?? date), order: old?.order ?? order)
        }
    }

    private(set) var windows: [UInt32: Window] = [:]
    private var order = 0

    var lineCount: Int { windows.values.reduce(0) { $0 + $1.lines.count } }

    // MARK: - Keys

    /// Case, spacing and the glyphs OCR confuses (I i l 1 |, O 0) aside, so a
    /// line read twice is one line. ("mail" and "mall" are one key: rare
    /// for whole lines, and a search finds both.)
    static func key(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var space = false
        for ch in text {
            if ch.isWhitespace { space = !out.isEmpty; continue }
            if space { out.append(" "); space = false }
            for c in ch.lowercased() {
                switch c {
                case "i", "1", "|": out.append("l")
                case "0": out.append("o")
                default: out.append(c)
                }
            }
        }
        return out
    }

    static func meaningful(_ text: String) -> Bool {
        var n = 0
        for ch in text where ch.isLetter || ch.isNumber {
            n += 1
            if n >= minAlphanumerics { return true }
        }
        return false
    }

    // MARK: - Told by the index

    /// The windows the window manager has now, from its latest snapshot.
    /// Titles go into the history as they change; a window missing from
    /// the snapshot is closed (and opens again if it comes back).
    mutating func noteWindows(_ present: [(id: UInt32, pid: Int32, app: String, title: String, tag: String?)], at date: Date) {
        var seen = Set<UInt32>()
        for w in present {
            seen.insert(w.id)
            if windows[w.id]?.pid != w.pid {
                windows[w.id] = nil
                windows[w.id] = Window(pid: w.pid, app: w.app, title: w.title, tag: w.tag)
            } else {
                windows[w.id]?.app = w.app
                windows[w.id]?.title = w.title
                windows[w.id]?.tag = w.tag
                windows[w.id]?.closedAt = nil
            }
            windows[w.id]?.see(.title, w.title, at: date, order: &order)
        }
        for (id, window) in windows where window.closedAt == nil && !seen.contains(id) {
            windows[id]?.closedAt = date
        }
    }

    /// Rows just read off a window. A new row that the row it replaced
    /// begins is that row, longer (text typed at the end of a line): it is
    /// one sighting, first seen when the shorter one was.
    mutating func record(_ id: UInt32, rows: [String], replaced: [String], at date: Date) {
        guard windows[id] != nil else { return }
        let shorter = replaced.filter(Self.meaningful).map(Self.key)
        for row in rows {
            windows[id]?.see(.screen, row, replacing: shorter, at: date, order: &order)
        }
    }

    /// Rows still on a window: seen again now.
    mutating func touch(_ id: UInt32, rows: [String], at date: Date) {
        record(id, rows: rows, replaced: [], at: date)
    }

    mutating func noteInput(_ id: UInt32, at date: Date) {
        windows[id]?.activeMinutes.insert(Int(date.timeIntervalSince1970 / 60))
        windows[id]?.lastInput = date
    }

    // MARK: - Forgetting

    /// Drops what was last seen more than `keep` ago, closed windows with
    /// nothing left, and the least recently seen lines beyond the caps.
    mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.keep)
        let minuteCutoff = Int(cutoff.timeIntervalSince1970 / 60)
        for id in Array(windows.keys) {
            guard var w = windows[id] else { continue }
            if let closed = w.closedAt, closed < cutoff {
                windows[id] = nil
                continue
            }
            w.lines = w.lines.filter { $0.value.lastSeen >= cutoff }
            if w.lines.count > Self.maxLinesPerWindow {
                let latest = w.lines.values.sorted {
                    $0.lastSeen == $1.lastSeen ? $0.order < $1.order : $0.lastSeen > $1.lastSeen
                }
                for line in latest.dropFirst(Self.maxLinesPerWindow) { w.lines[line.slot] = nil }
            }
            w.activeMinutes = w.activeMinutes.filter { $0 >= minuteCutoff }
            windows[id] = w
        }
        let total = lineCount
        guard total > Self.maxLines else { return }
        // Resolve equal timestamps across windows by arrival, independently
        // of the order in which the dictionary happens to visit the windows.
        let all = windows.flatMap { id, w in w.lines.values.map { (id: id, line: $0) } }
        let oldest = all.sorted { ($0.line.lastSeen, $0.line.order) < ($1.line.lastSeen, $1.line.order) }
        for (id, line) in oldest.prefix(total - Self.maxLines) {
            windows[id]?.lines[line.slot] = nil
        }
    }

    mutating func removeAll() {
        windows = [:]
    }
}

// MARK: - Evidence for a question

/// What the history says about each window for one question: the lines
/// that were on it earlier and are gone now (those matching the question
/// first, with the lines read beside them, then the most recent), its
/// earlier titles, and when the user last worked in it. Formatted for the
/// model, each line prefixed with when it was seen.
package enum HistoryEvidence {
    package struct ForWindow: Equatable, Sendable {
        package let earlier: [String]
        package let lastActive: Date?
        package let activeMinutes: Int
    }

    package struct Closed: Equatable, Sendable {
        package let id: UInt32
        package let app: String
        package let title: String
        package let tag: String?
        package let closedAt: Date
        package let earlier: [String]
    }

    /// Lines kept for every window whatever the question; the rest of
    /// `budget` goes to the windows whose history matches it, best first.
    static let recentPerWindow = 400
    static let hitsPerWindow = 6_000
    static let closedShown = 12

    /// `onScreen(id)` is the keys of the rows the index sees on that window
    /// now (they are in its `text` already). `clock` formats a time of day.
    static func select(
        _ history: TextHistory,
        windows ids: [UInt32],
        onScreen: (UInt32) -> Set<String>,
        terms: [String],
        budget: Int,
        clock: (Date) -> String
    ) -> (windows: [UInt32: ForWindow], closed: [Closed]) {
        let needles = Set(terms).map { variants($0).map(\.needle) }
        let open = Set(ids)
        let closedIDs = history.windows
            .filter { $0.value.closedAt != nil && !open.contains($0.key) }
            .compactMap { id, w in w.closedAt.map { (id: id, date: $0) } }
            .sorted { $0.date > $1.date }.map(\.id)

        struct Candidate {
            let id: UInt32
            let window: TextHistory.Window
            let lines: [TextHistory.Sighting]
            let hits: [Int]
            let score: Int
        }
        var candidates: [Candidate] = []
        var closedCount = 0
        for id in ids + closedIDs {
            guard let w = history.windows[id] else { continue }
            let visible = w.closedAt == nil ? onScreen(id) : []
            let lines = w.sightings.filter { s in
                s.kind == .title ? s.text != w.title || w.closedAt != nil : !visible.contains(s.key)
            }
            let scores = lines.map { line in
                needles.count { forms in forms.contains { line.key.contains($0) } }
            }
            let hits = lines.indices.filter { scores[$0] > 0 }.sorted {
                (scores[$0], lines[$0].lastSeen) > (scores[$1], lines[$1].lastSeen)
            }
            let score = hits.first.map { scores[$0] } ?? 0
            if w.closedAt != nil {
                guard closedCount < closedShown, closedCount < 4 || score > 0 else { continue }
                closedCount += 1
            }
            candidates.append(Candidate(id: id, window: w, lines: lines, hits: hits, score: score))
        }

        let recent = min(recentPerWindow, budget / (2 * max(1, candidates.count)))
        var hitBudget = max(0, budget - recent * candidates.count)
        var selected: [UInt32: [String]] = [:]
        for c in candidates.sorted(by: { $0.score > $1.score }) {
            let limit = min(hitsPerWindow, hitBudget)
            var remaining = limit
            var clipped = false
            var chosen: [Int: String] = [:]
            func take(_ index: Int) -> Bool {
                if chosen[index] != nil { return true }
                let line = format(c.lines[index], clock: clock)
                let cost = line.count + 1
                guard cost <= remaining else { clipped = true; return false }
                remaining -= cost
                chosen[index] = line
                return true
            }
            for i in c.hits {
                guard take(i) else { break }
                for j in [i - 1, i + 1] where c.lines.indices.contains(j) && c.lines[j].kind == .screen {
                    _ = take(j)
                }
            }
            // Even one skipped neighbour means the full matching set needed
            // more than this quota. Reserve the entire quota in that case.
            hitBudget -= clipped ? limit : limit - remaining
            remaining = recent
            for i in c.lines.indices.sorted(by: { c.lines[$0].lastSeen > c.lines[$1].lastSeen }) {
                guard take(i) else { break }
            }
            selected[c.id] = chosen.keys.sorted().compactMap { chosen[$0] }
        }

        var windows: [UInt32: ForWindow] = [:]
        var closed: [Closed] = []
        for c in candidates {
            let w = c.window
            let earlier = selected[c.id] ?? []
            if let date = w.closedAt {
                closed.append(Closed(id: c.id, app: w.app, title: w.title, tag: w.tag, closedAt: date, earlier: earlier))
            } else {
                windows[c.id] = ForWindow(earlier: earlier, lastActive: w.lastInput, activeMinutes: w.activeMinutes.count)
            }
        }
        return (windows, closed)
    }

    static func format(_ s: TextHistory.Sighting, clock: (Date) -> String) -> String {
        let from = clock(s.firstSeen), to = clock(s.lastSeen)
        let when = from == to ? from : "\(from)–\(to)"
        return s.kind == .title ? "\(when) title: \(s.text)" : "\(when) \(s.text)"
    }

    /// A term and the forms of it worth looking for (plural, -ing, -ed
    /// dropped), keyed like history lines so OCR's look-alikes match.
    static func variants(_ term: String) -> [(term: String, needle: String)] {
        let key = TextHistory.key(term)
        var forms = [key]
        for suffix in ["ing", "ed", "es", "s"] where key.count - suffix.count >= 4 && key.hasSuffix(suffix) {
            forms.append(String(key.dropLast(suffix.count)))
        }
        return forms.map { (term, $0) }
    }
}
