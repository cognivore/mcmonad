import Foundation
import MCLater

/// One view of the inbox for a single pass through the filter.
struct LauncherInbox {
    static let missingBeadHint = "That bead is no longer open. Esc goes back to the list."

    let snapshot: LaterSnapshot?
    let problem: String?
    let source: LaterSource?
    let now: Date

    @MainActor
    func commands(_ query: LauncherQuery) -> [LauncherRow] {
        guard let words = LaterVerb.words(in: query.text) else { return [] }
        // Saying “later” alone browses the inbox even over a focused window.
        if words.isEmpty, query.input == .speech { return [.later(Later.browseRow(snapshot: snapshot))] }
        var rows: [LauncherRow] = [.later(Later.saveRow(words: words, source: source, snapshot: snapshot))]
        if words.isEmpty, source != nil {
            rows.append(.later(Later.browseRow(snapshot: snapshot)))
        }
        return rows
    }

    private var beads: [LauncherRow] {
        guard let snapshot else { return [] }
        return Later.beadRows(snapshot, now: now).map(LauncherRow.later)
    }

    var searchable: [LauncherRow] {
        beads + [.later(Later.viewRow)]
    }

    @MainActor
    func list(_ query: LauncherQuery, recent: RecentUse) -> [LauncherRow] {
        var rows: [LauncherRow] = []
        if let problem { rows.append(.hint("⚠ " + problem)) }
        guard let snap = snapshot else { return rows + [.hint("Reading the inbox…")] }
        if snap.unreadableCount > 0 {
            rows.append(.hint("\(snap.unreadableCount) bead(s) could not be read; `\(Later.cliName) list` shows them"))
        }
        if query.text.isEmpty {
            rows.append(.hint("\(snap.readyCount) ready · \(snap.startedCount) started · \(snap.beads.count) open · ↩ on one shows what you can do"))
            let items = beads
            if items.isEmpty {
                rows.append(.hint("Nothing saved. Type “later <note>” in any mode to save it with the window you are in."))
            }
            return rows + [.later(Later.viewRow)] + items
        }
        // An explicit command already has its own save row above the list.
        if LaterVerb.words(in: query.text) != nil { return rows }
        return rows + query.ranked(searchable, recent: recent)
            + [.later(Later.saveRow(words: query.text, source: source, snapshot: snap))]
    }

    func actions(_ id: BeadID, originAlive: (LaterOrigin?) -> Bool) -> [LauncherRow] {
        guard let snapshot, let bead = snapshot.bead(id) else {
            return [.hint(Self.missingBeadHint)]
        }
        let detail = Later.beadRow(bead, now: now).detail.map { LauncherRow.Detail($0) }
        let actions = Later.actionRows(bead, originAlive: originAlive(bead.origin))
        return [.hint(bead.title, detail: detail)] + actions.map(LauncherRow.later)
    }
}
