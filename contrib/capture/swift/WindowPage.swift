import MCSearch

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// A read starts in crop coordinates. Only classification against its
/// sample can turn a local box into a page line.
struct FoundLine: Equatable, Sendable {
    let rect: PixelRect
    let text: String
}

struct PageLine: Equatable, Sendable {
    let rect: PixelRect
    let text: String
}

/// Why the engine gave nothing for a part. The part stays unread.
package struct ReadFault: Error, Equatable, Sendable {
    package let reason: String
}

/// What one look at a window cost.
package struct GlanceWork: Equatable, Sendable {
    package internal(set) var readPixels = 0
    package internal(set) var reads = 0
    /// Lines that are new or replaced, as rows of text, top to bottom.
    package internal(set) var newRows: [String] = []
    /// The rows those replaced.
    package internal(set) var replacedRows: [String] = []
    /// Why the engine stopped, when it did.
    package internal(set) var fault: ReadFault?
}

/// What a window says, as far as it has been read, and the strips of its
/// last capture to tell the next one by. The rules are ocr-predictor's,
/// learned on ZoeVM's screens: text is believed for as long as its pixels
/// stay the same; when they change only what changed is read, with the
/// whole lines it touches and a little screen around it; a read never takes
/// more pixels than it was allowed, and what it did not get to is unread and
/// read next time. Two things are this page's own: a scroll moves the lines
/// it carried instead of making them unread, and a window's lines go on to
/// its history as they are read.
///
/// Pure: the engine is a closure, and no pixel is kept.
package struct WindowPage: Sendable {
    package init() {}

    /// Pixels read around what changed: an engine reads a glyph badly when
    /// the image ends at its edge. Sized for a 2× capture; a 1× one simply
    /// gets twice the margin.
    static let pad = 12
    /// A line this near the edge of what was read may have been cut by it,
    /// unless that edge is the window's own.
    static let edge = 3
    /// The fewest rows of a large part read at once: taller than any line.
    static let band = 192
    /// Unread parts kept apart; more are read as one.
    static let maxParts = 16

    private(set) var tiles: PixelTiles?
    private(set) var lines: [PageLine] = []
    private(set) var unread: [PixelRect] = []

    var bounds: PixelRect? { tiles?.bounds }
    var isFullyRead: Bool { tiles != nil && unread.isEmpty }

    // MARK: - Folding in a capture

    /// Folds a new capture in: lines that kept their pixels stay, lines that
    /// scrolled intact move with them, and everything else that changed is
    /// unread. Returns what changed; nil for a first capture or one of
    /// another size (a resized window is another picture: all of it is
    /// unread and its old lines go).
    @discardableResult
    mutating func observe(_ new: PixelTiles) -> PixelChange? {
        guard let old = tiles, let change = PixelChange.between(old, new) else {
            tiles = new
            lines = []
            unread = [new.bounds]
            return nil
        }
        tiles = new
        if change.isNone { return change }
        let shift = change.shift
        var moved: [PageLine] = [], stayed: [PageLine] = [], stale: [PageLine] = []
        for line in lines {
            // A line can be in both places: text repeated a scroll apart (a
            // log printing the same word in every row) stayed where it was
            // and scrolled up as well.
            let shifted = line.rect.shifted(dy: -shift)
            let still = PixelChange.stayed(line.rect, old, new)
            let scrolled = PixelChange.scrolledIn(shifted, old, new, shift: shift)
            if still { stayed.append(line) }
            if scrolled { moved.append(PageLine(rect: shifted, text: line.text)) }
            if still || scrolled { continue }
            if shift == 0
                || (new.bounds.holds(shifted) && !PixelChange.stayed(shifted, old, new)) {
                // Changed under it: kept where its pixels most likely are
                // now and read again there, so it is replaced as a whole.
                // (After a scroll, a place whose pixels did not change holds
                // what it held, a fixed header say: the line is not there.)
                stale.append(PageLine(rect: shifted, text: line.text))
            }
            // Otherwise it scrolled out of the window: whatever took its
            // place scrolled in intact (and moved with its own lines) or
            // is damage. Its words are in the history already.
        }
        // Lines in one place are one line. What scrolled wins over what
        // merely looks as it did: a word repeated in every row ("Compiling")
        // stays put pixel for pixel, yet the line that scrolled over it is
        // the whole of what is there now.
        var placed: [PageLine] = []
        for line in moved + stayed + stale
        where !placed.contains(where: { $0.rect.centres(line.rect) || line.rect.centres($0.rect) }) {
            placed.append(line)
        }
        lines = placed.sorted { ($0.rect.y, $0.rect.x) < ($1.rect.y, $1.rect.x) }
        var parts = change.damage + stale.map(\.rect)
        for part in unread {
            // An unread part may have scrolled, or may be in a part that
            // did not: it stays unread in both places.
            parts.append(part)
            if shift != 0, let moved = part.shifted(dy: -shift).clipped(to: new.bounds) { parts.append(moved) }
        }
        unread = Self.apart(parts.compactMap { $0.clipped(to: new.bounds) })
        if unread.count > Self.maxParts, let all = unread.reduce(nil, { ($0 ?? $1).with($1) }) as PixelRect? {
            unread = [all]
        }
        return change
    }

    // MARK: - Reading

    /// Reads the unread parts, the smallest first, until `budget` pixels
    /// have been handed to `engine` or it fails. `engine` is given a box of
    /// the latest capture and answers in that box's own pixels.
    ///
    /// A change is not always as wide or as tall as the line it is in: a
    /// line that scrolled in under one of the same length differs only where
    /// their words differ. When a read cuts a line the change reaches into,
    /// the part grows on that side (to the window's width along a row, by
    /// the line's height up or down) and is read again, twice at most.
    mutating func read(budget: Int,
                       engine: (PixelRect) -> Result<[FoundLine], ReadFault>) -> GlanceWork {
        var work = GlanceWork()
        guard let field = bounds else { return work }
        var left = budget
        let parts = Self.scopes(unread, lines: lines, field: field).sorted { $0.area < $1.area }
        partsLoop: for first in parts {
            var part = first
            var regrown = 0
            while true {
                let whole = part.grown(Self.pad, within: field)
                // A part larger than what is left is read from its top, a
                // band at a time, if a band worth reading is left.
                let rows = min(whole.h, left / max(1, whole.w))
                guard rows > 0 else { continue partsLoop }
                if rows < whole.h, rows < Self.band, left < budget { break partsLoop }
                let sample = PixelRect(x: whole.x, y: whole.y, w: whole.w, h: rows)
                let found: [FoundLine]
                switch engine(sample) {
                case .failure(let fault):
                    work.fault = fault   // not asked again now: the part stays unread
                    return work
                case .success(let lines): found = lines
                }
                work.reads += 1
                work.readPixels += sample.area
                left -= sample.area
                let read = Self.classify(found, part: part, sample: sample, field: field)
                let banded = sample.bottom < whole.bottom
                var later: PixelRect?
                if !banded, regrown < 2, let bigger = read.grown {
                    if bigger.grown(Self.pad, within: field).area <= left {
                        part = bigger
                        regrown += 1
                        continue
                    }
                    // It does not fit what is left of this look: keep what
                    // this read found, and read the grown part next time.
                    later = bigger
                }
                // A band ends just above the first line cut by its lower edge.
                let done: PixelRect = banded
                    ? PixelRect(x: part.x, y: part.y, w: part.w, h: max(0, read.end - part.y))
                    : part
                if done.h == 0 { break partsLoop }   // nothing whole fitted: the part waits for a bigger budget
                let replaced = lines.filter { done.centres($0.rect) }
                let fresh = read.intact.filter { done.centres($0.rect) }
                lines.removeAll { done.centres($0.rect) }
                lines.append(contentsOf: fresh)
                lines.sort { ($0.rect.y, $0.rect.x) < ($1.rect.y, $1.rect.x) }
                work.newRows += Self.rows(fresh)
                work.replacedRows += Self.rows(replaced)
                unread.removeAll { part.holds($0) || first.holds($0) }
                if done.h < part.h {
                    unread.append(PixelRect(x: part.x, y: done.bottom, w: part.w, h: part.h - done.h))
                }
                if let later { unread.append(later) }
                break
            }
        }
        return work
    }

    /// One pass over sample-local boxes supplies whole text, the earliest
    /// cut at the bottom of a band, and the next crop for a full read.
    static func classify(_ found: [FoundLine], part: PixelRect, sample: PixelRect, field: PixelRect)
        -> (intact: [PageLine], end: Int, grown: PixelRect?) {
        let local = PixelRect(x: 0, y: 0, w: sample.w, h: sample.h)
        var intact: [PageLine] = []
        var end = min(sample.bottom, part.bottom)
        var grown = part
        for observation in found {
            guard let box = observation.rect.clipped(to: local) else { continue }
            let line = box.shifted(dx: sample.x, dy: sample.y)
            let side = (line.x < sample.x + edge && sample.x > field.x)
                || (line.right + edge > sample.right && sample.right < field.right)
            let top = line.y < sample.y + edge && sample.y > field.y
            let bottom = line.bottom + edge > sample.bottom && sample.bottom < field.bottom
            if !side && !top && !bottom {
                intact.append(PageLine(rect: line, text: observation.text))
                continue
            }
            if bottom && line.y > part.y { end = min(end, line.y) }
            guard line.meets(part) else { continue }
            if side { grown = grown.with(line.across(field)) }
            let reach = max(2 * line.h, band / 4)
            if top { grown = grown.with(line.shifted(dy: -reach)) }
            if bottom { grown = grown.with(line.shifted(dy: reach)) }
        }
        let clipped = grown.clipped(to: field)
        return (intact, end, clipped == part ? nil : clipped)
    }

    /// The window's text: its lines as rows, top to bottom.
    package var text: String { Self.rows(lines).joined(separator: "\n") }

    /// The rows on screen, for touching up their history.
    package var rows: [String] { Self.rows(lines) }

    // MARK: - Pure geometry (ocr-predictor's, at retina scale)

    /// Lines to rows: lines whose middles are within half a line height of
    /// each other are one row, left to right; rows run top to bottom.
    static func rows(_ lines: [PageLine]) -> [String] {
        TextSearch.readingOrder(lines, midY: { $0.rect.y + $0.rect.h / 2 },
                                height: \.rect.h, minX: \.rect.x, text: \.text)
    }

    /// Whether `line` is one the changed `part` touches or goes on from: it
    /// shares a row with it and is no further from it, along that row, than
    /// a line is tall. Text written at the end of a line is that line, longer.
    static func continues(_ part: PixelRect, _ line: PixelRect) -> Bool {
        let reach = max(pad, min(part.h, line.h))
        let beside = PixelRect(x: part.x - reach, y: part.y, w: part.w + 2 * reach, h: part.h)
        return beside.meets(line)
    }

    /// `parts`, with those that meet or go on from each other made one,
    /// until none do.
    static func apart(_ parts: [PixelRect]) -> [PixelRect] {
        var parts = parts
        while true {
            var merged: [PixelRect] = []
            for part in parts {
                if let i = merged.firstIndex(where: { continues($0, part) || continues(part, $0) }) {
                    merged[i] = merged[i].with(part)
                } else {
                    merged.append(part)
                }
            }
            if merged.count == parts.count { return merged }
            parts = merged
        }
    }

    /// What is read to bring `damage` up to date. A line is read whole or
    /// not at all: a part runs the window's width (Vision drops a glyph it
    /// is shown with too little beside it, and a row-high strip of a whole
    /// window is a few hundredths of a second), takes in every line it
    /// touches or goes on from, then every line whose middle it holds.
    /// Lines merely above or below are left: taking those in too is how a
    /// whole page gets read again.
    static func scopes(_ damage: [PixelRect], lines: [PageLine], field: PixelRect) -> [PixelRect] {
        var scopes = damage.map { part in
            lines.filter { continues(part, $0.rect) }.reduce(part.across(field)) { $0.with($1.rect) }
        }
        while true {
            let before = scopes
            scopes = scopes.map { scope in
                lines.filter { scope.centres($0.rect) }.reduce(scope) { $0.with($1.rect) }
            }
            scopes = apart(scopes)
            if scopes == before { return scopes }
        }
    }
}
