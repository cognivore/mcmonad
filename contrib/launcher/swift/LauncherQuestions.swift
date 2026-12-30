import Foundation
import MCAsk
import MCIndex
import MCSearch
import MCWindowModel

/// Bound to one sheet and one query. Dismissal and the first response both
/// consume the pending request. Late callbacks cannot approve its successor.
struct QuestionApproval<Sheet: AnyObject> {
    enum Response: Equatable {
        case stale, cancelled, send(ApprovedQuestion)
    }

    private var pending: (sheet: Sheet, query: WhereIsQuery, reindex: Bool)?
    var isOpen: Bool { pending != nil }

    mutating func present(_ query: WhereIsQuery, reindex: Bool, on sheet: Sheet) -> Bool {
        guard pending == nil else { return false }
        pending = (sheet, query, reindex)
        return true
    }

    mutating func dismiss() -> Sheet? {
        defer { pending = nil }
        return pending?.sheet
    }

    mutating func resolve(_ sheet: Sheet, confirmed: Bool) -> Response {
        guard let request = pending, request.sheet === sheet else { return .stale }
        pending = nil
        guard confirmed else { return .cancelled }
        return .send(ApprovedQuestion(query: request.query, reindex: request.reindex))
    }
}

struct ApprovedQuestion: Equatable {
    let query: WhereIsQuery
    let reindex: Bool

    fileprivate init(query: WhereIsQuery, reindex: Bool) {
        self.query = query
        self.reindex = reindex
    }
}

/// Keep the query, window ownership and display names for closed windows.
/// A match is resolved against a new snapshot before offering to focus anything.
struct WindowQuestion: Equatable {
    let query: WhereIsQuery
    private enum Owner: Equatable {
        case live(Int32), closed(String), ambiguous
    }
    private let owners: [UInt32: Owner]

    init(_ query: WhereIsQuery, snapshot: OverlaySnapshot?, closedWindows: [Ask.ManifoldClosedWindow]) {
        self.query = query
        var owners: [UInt32: Owner] = [:]
        func record(_ owner: Owner, for id: UInt32) {
            owners[id] = owners[id] == nil ? owner : .ambiguous
        }
        snapshot?.visitWindows { window, _ in record(.live(window.pid), for: window.windowId) }
        for gone in closedWindows {
            let body = gone.title.isEmpty ? gone.app : "\(gone.app) — \(gone.title)"
            let title = "\(body)   ·  closed \(gone.closedAt)" + (gone.workspace.map { " (was on \($0))" } ?? "")
            record(.closed(title), for: gone.id)
        }
        self.owners = owners
    }

    /// Called only after approval for this search. Bound the history and the
    /// current excerpts independently, as the two sources share a prompt.
    @MainActor
    static func evidence(for search: ApprovedQuestion, snapshot snap: OverlaySnapshot, index: ScreenIndex?) -> Ask.Manifold {
        let query = search.query
        var history: [UInt32: Ask.WindowHistory] = [:]
        var closed: [Ask.ManifoldClosedWindow] = []
        if let index, index.isEnabled {
            var ids: [UInt32] = []
            snap.visitWindows { window, _ in ids.append(window.windowId) }
            let found = index.evidence(windows: ids, terms: query.terms, budget: 40_000)
            for (id, e) in found.windows {
                history[id] = Ask.WindowHistory(earlier: e.earlier, lastActive: e.lastActive.map(ScreenIndex.hhmm),
                                                activeMinutes: e.activeMinutes)
            }
            closed = found.closed.map {
                Ask.ManifoldClosedWindow(id: $0.id, app: $0.app, title: $0.title, workspace: $0.tag,
                                         closedAt: ScreenIndex.hhmm($0.closedAt), earlier: $0.earlier)
            }
        }
        return Ask.manifold(
            question: query.question,
            snapshot: snap,
            text: { index?.entry(for: $0)?.text },
            history: { history[$0] },
            closed: closed,
            budget: 40_000,
            perWindow: 1_200
        )
    }

    @MainActor
    func results(_ matches: [WhereIs.Match], snapshot: OverlaySnapshot?, coverage: String) -> [LauncherRow] {
        var live: [UInt32: LauncherRow] = [:]
        var seen: Set<UInt32> = []
        snapshot?.visitWindows { window, tag in
            let id = window.windowId
            // A repeated number in either snapshot has no unique target.
            if seen.insert(id).inserted, owners[id] == .live(window.pid) {
                live[id] = .window(window, tag: tag)
            } else {
                live[id] = nil
            }
        }
        let rows = matches.compactMap { match in
            result(id: match.windowId, reason: match.reason, live: live)
        }
        if rows.isEmpty {
            return [.hint("No match for “\(query.question)”. Screen evidence: \(coverage).")]
        }
        return rows
    }

    private func result(id: UInt32, reason: String, live: [UInt32: LauncherRow]) -> LauncherRow? {
        let detail = LauncherRow.Detail(reason, ranges: TextSearch.ranges(of: query.terms, in: reason))
        switch owners[id] {
        case .live:
            return live[id]?.withDetail(detail)
        case .closed(let title):
            return .hint(title, detail: detail)
        case .ambiguous, nil:
            return nil
        }
    }
}

/// This view reads only cached summaries. Refresh belongs to the opt-in cache.
enum WorkspaceSummaries {
    static func results(_ report: WhatsUpCache.Report?, lastPassEnded: Date?) -> [LauncherRow] {
        guard let report else {
            return [.hint("What's up monitoring is off. No background summaries are sent to OpenAI or Anthropic."),
                    .hint("Use the mcmonad menu to share window titles and screen text for one hour.")]
        }
        let stamps = [report.summariesAsOf.map { "summaries \(ScreenIndex.hhmm($0))" },
                      lastPassEnded.map { "screens read \(ScreenIndex.hhmm($0))" }].compactMap { $0 }
        let cached = stamps.isEmpty ? "Nothing cached yet" : "Cached · " + stamps.joined(separator: " · ")
        let rows: [LauncherRow] = report.rows.map { r in
            let head: String
            if let s = r.summary {
                head = s.summary + (r.refreshing ? "   (refreshing…)" : "")
            } else {
                head = r.refreshing ? "summarising…" : "no summary given"
            }
            return LauncherRow(
                title: "\(r.tag)   ·  \(head)",
                action: .viewWorkspace(tag: r.tag),
                detail: .init("why: " + (r.summary?.reason ?? "…"))
            )
        }
        return [.hint("\(cached) · \(report.minutes) min left · “! what's up” re-reads every window")]
            + (rows.isEmpty ? [.hint("No workspace has any window.")] : rows)
    }
}
