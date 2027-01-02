import Foundation
import MCAsk
import MCIndex
import MCSearch
import MCNotice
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
        var entries = snapshot?.windows.map { ($0.window.windowId, Owner.live($0.window.pid)) } ?? []
        for gone in closedWindows {
            let body = windowCaption(app: gone.app, title: gone.title)
            let title = "\(body)   ·  closed \(gone.closedAt)" + (gone.workspace.map { " (was on \($0))" } ?? "")
            entries.append((gone.id, .closed(title)))
        }
        owners = Dictionary(entries, uniquingKeysWith: { _, _ in .ambiguous })
    }

    /// Called only after approval for this search. Bound the history and the
    /// current excerpts independently, as the two sources share a prompt.
    @MainActor
    static func evidence(for search: ApprovedQuestion, snapshot snap: OverlaySnapshot, index: ScreenIndex?) -> Ask.Manifold {
        let query = search.query
        let active = index.flatMap { $0.isEnabled ? $0 : nil }
        let history = active?.evidence(windows: snap.windows.map(\.window.windowId), terms: query.terms, budget: 40_000)
        return Ask.manifold(
            question: query.question,
            snapshot: snap,
            text: { active?.entry(for: $0)?.text },
            history: history,
            budget: 40_000,
            perWindow: 1_200
        )
    }

    func results(_ matches: [WhereIs.Match], snapshot: OverlaySnapshot?, coverage: String) -> [LauncherRow] {
        let windows = snapshot?.uniqueWindows ?? []
        let current = Dictionary(uniqueKeysWithValues: windows.lazy.map { ($0.window.windowId, $0) })
        let terms = query.terms
        let rows = matches.compactMap { match -> LauncherRow? in
            let row: LauncherRow
            switch owners[match.windowId] {
            case .live(let pid):
                guard let entry = current[match.windowId], entry.window.pid == pid else { return nil }
                row = .window(entry)
            case .closed(let title): row = .hint(title)
            case .ambiguous, nil: return nil
            }
            let ranges = TextSearch.ranges(of: terms, in: match.reason)
            return row.withDetail(.init(match.reason, ranges: ranges))
        }
        if rows.isEmpty {
            return [.hint("No match for “\(query.question)”. Screen evidence: \(coverage).")]
        }
        return rows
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
