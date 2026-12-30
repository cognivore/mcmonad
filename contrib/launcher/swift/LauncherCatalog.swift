import Foundation
import MCAsk
import MCSearch
import MCWindowModel

/// A snapshot for one opening of the launcher. Index text is read on demand.
@MainActor
struct LauncherCatalog {
    let commands: [LauncherRow]
    let newWindows: [LauncherRow]
    let windows: [LauncherRow]

    init(apps: [AppIndex.AppEntry], displays: [(AttachedDisplay, ScreenRole)],
         snapshot: OverlaySnapshot?, summariesEnabled: Bool) {
        var run: [LauncherRow] = [.timer(.prompt), .screenshot(.interactive), .whatsUp(enabled: summariesEnabled)]
        for (display, current) in displays {
            for role in ScreenRole.allCases where role != current {
                let size = "\(Int(display.frame.width))×\(Int(display.frame.height))"
                run.append(LauncherRow(
                    title: "Screen \(display.name) (\(size), now \(current.label)) → make \(role.label)",
                    action: .setScreenRole(uuid: display.uuid, role: role),
                    haystack: "screen display monitor \(display.name) \(current.label) \(role.label)".lowercased()
                ))
            }
        }

        // Keep the built-in Screenshot command in place of the system app.
        var open = run
        for app in apps where app.bundleId != "com.apple.screenshot.launcher" {
            let key = RecentUse.app(bundleId: app.bundleId, path: app.url.path)
            run.append(LauncherRow(title: app.name, action: .launchApp(app), haystack: app.haystack, recentKey: key))
            open.append(LauncherRow(title: "\(app.name) — new window here", action: .newWindow(app),
                                    haystack: app.haystack, recentKey: key))
        }
        commands = run
        newWindows = open
        windows = Self.windowRows(snapshot)
    }

    static func windowRows(_ snapshot: OverlaySnapshot?) -> [LauncherRow] {
        var rows: [LauncherRow] = []
        snapshot?.visitWindows { rows.append(.window($0, tag: $1)) }
        return rows
    }
}

extension OverlaySnapshot {
    func visitWindows(_ visit: (OverlayWindowEntry, String) -> Void) {
        for screen in screens {
            for window in screen.windows { visit(window, screen.workspaceTag) }
        }
        for workspace in hiddenWorkspaces {
            for window in workspace.windows { visit(window, workspace.tag) }
        }
    }
}

/// A leading bang requests fresh evidence for a question or another window for an app.
/// A recognised command precedes ordinary matches in every mode.
@MainActor
struct LauncherQuery {
    let text: String
    let bang: Bool
    let builtin: LauncherRow?

    init(_ raw: String, summariesEnabled: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        bang = trimmed.hasPrefix("!")
        text = bang ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed
        if let query = WhereIsQuery(text) {
            builtin = LauncherRow(title: "Ask \(Ask.Engine.allCases[0].model) where “\(query.question)” is",
                                  action: .whereIs(query, reindex: bang))
        } else if WhatsUp.matches(text) {
            builtin = .whatsUp(enabled: summariesEnabled, reindex: bang)
        } else if let command = ScreenshotCommand(text) {
            builtin = .screenshot(command)
        } else if let command = TimerCommand(text) {
            builtin = .timer(command)
        } else {
            builtin = nil
        }
    }

    func commands(in catalog: LauncherCatalog, saved: @autoclosure () -> [LauncherRow],
                  recent: RecentUse) -> [LauncherRow] {
        let base = bang ? catalog.newWindows : catalog.commands
        guard !text.isEmpty else { return ranked(base, recent: recent) }
        let candidates = base.filter { row in
            switch (builtin?.action, row.action) {
            case (.timer, .timer), (.screenshot, .screenshot), (.whatsUp, .whatsUp): return false
            default: return true
            }
        }
        return ranked(candidates + saved(), recent: recent)
    }

    /// Any title match outranks an OCR excerpt. Equal scores prefer recent use,
    /// then the original order. Empty searches never touch the screen index.
    func ranked(_ rows: [LauncherRow], recent: RecentUse,
                evidence: (UInt32) -> (text: String, lower: String)? = { _ in nil }) -> [LauncherRow] {
        if text.isEmpty { return RecentUse.order(rows) { recent.stamp($0.recentKey) } }
        let lower = text.lowercased()
        let terms = TextSearch.terms(text)
        var hits: [(row: LauncherRow, score: Int, stamp: UInt64)] = []
        for row in rows {
            if let score = FuzzyMatch.score(query: lower, in: row.haystack) {
                hits.append((row, score, recent.stamp(row.recentKey)))
            } else if case .focusWindow(let id, _) = row.action, let entry = evidence(id),
                      let hit = TextSearch.hit(terms: terms, in: entry.text, lower: entry.lower) {
                let detail = LauncherRow.Detail(hit.snippet, ranges: hit.ranges)
                hits.append((row.withDetail(detail), 0, recent.stamp(row.recentKey)))
            }
        }
        return hits.sorted {
            $0.score == $1.score ? $0.stamp > $1.stamp : $0.score > $1.score
        }.map(\.row)
    }
}
