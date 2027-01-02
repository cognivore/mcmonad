import Foundation
import MCAsk
import MCNotice
import MCSearch
import MCWindowModel

/// Snapshot the windows on opening. Only command mode needs an app scan.
@MainActor
final class LauncherCatalog {
    let windows: [LauncherRow]
    private let loadCommands: () -> [LauncherRow]
    private(set) lazy var commands = loadCommands()

    init(apps: @escaping () -> [AppIndex.AppEntry], displays: [(AttachedDisplay, ScreenRole)],
         snapshot: OverlaySnapshot?, summariesEnabled: Bool) {
        windows = snapshot?.windows.map { .window($0.window, tag: $0.tag) } ?? []
        loadCommands = {
            var run: [LauncherRow] = [.timer(.prompt), .screenshot(.interactive), .whatsUp(enabled: summariesEnabled)]
            for (display, current) in displays {
                let size = display.frame.displaySizeLabel
                for role in ScreenRole.allCases where role != current {
                    run.append(LauncherRow(
                        title: "Screen \(display.name) (\(size), now \(current.label)) → make \(role.label)",
                        action: .setScreenRole(uuid: display.uuid, role: role),
                        haystack: "screen display monitor \(display.name) \(current.label) \(role.label)".lowercased()
                    ))
                }
            }

            // Keep the built-in Screenshot command in place of the system app.
            for app in apps() where app.bundleId != "com.apple.screenshot.launcher" {
                let key = RecentUse.app(bundleId: app.bundleId, path: app.url.path)
                run.append(LauncherRow(title: app.name, action: .launchApp(app), haystack: app.haystack, recentKey: key))
            }
            return run
        }
    }
}

/// A leading bang requests fresh evidence for a question or another window for an app.
/// A recognised command precedes ordinary matches in every mode.
@MainActor
struct LauncherQuery {
    enum Input { case field, speech }

    let input: Input
    let text: String
    let bang: Bool
    let builtin: LauncherRow?

    init(_ raw: String, summariesEnabled: Bool, input: Input = .field) {
        self.input = input
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        bang = trimmed.hasPrefix("!")
        text = bang ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed
        // The field's ! prefix still requests a new app window during dictation.
        // Only a typed question requests a new screen pass.
        let reindex = bang && input == .field
        if let query = WhereIsQuery(text) {
            builtin = LauncherRow(title: "Ask \(Ask.Engine.allCases[0].model) where “\(query.question)” is",
                                  action: .whereIs(query, reindex: reindex))
        } else if WhatsUp.matches(text) {
            builtin = .whatsUp(enabled: summariesEnabled, reindex: reindex, input: input)
        } else if let command = ScreenshotCommand(text) {
            builtin = .screenshot(command)
        } else if let command = TimerCommand(text) {
            builtin = .timer(command, input: input)
        } else {
            builtin = nil
        }
    }

    func suggestions(in inbox: LauncherInbox?) -> [LauncherRow] {
        if let builtin { return [builtin] }
        return inbox?.commands(self) ?? []
    }

    func commands(in catalog: LauncherCatalog, saved: @autoclosure () -> [LauncherRow],
                  recent: RecentUse) -> [LauncherRow] {
        ranked(text.isEmpty ? catalog.commands : catalog.commands + saved(), recent: recent)
    }

    /// Any title match outranks an OCR excerpt. Equal scores prefer recent use,
    /// then the original order. Empty searches never touch the screen index.
    func ranked(_ rows: [LauncherRow], recent: RecentUse,
                evidence: (UInt32) -> (text: String, lower: String)? = { _ in nil }) -> [LauncherRow] {
        let lower = text.lowercased()
        let terms = TextSearch.terms(text)
        var hits: [(index: Int, score: Int, stamp: UInt64, detail: LauncherRow.Detail?)] = []
        for (i, row) in rows.enumerated() {
            switch (builtin?.action, row.action) {
            case (.timer, .timer), (.screenshot, .screenshot), (.whatsUp, .whatsUp): continue
            default: break
            }
            if let score = text.isEmpty ? 0 : FuzzyMatch.score(query: lower, in: row.haystack) {
                hits.append((i, score, recent.stamp(row.recentKey), nil))
            } else if case .focusWindow(let id, _) = row.action, !terms.isEmpty, let entry = evidence(id),
                      let hit = TextSearch.hit(terms: terms, in: entry.text, lower: entry.lower) {
                let detail = LauncherRow.Detail(hit.snippet, ranges: hit.ranges)
                hits.append((i, 0, recent.stamp(row.recentKey), detail))
            }
        }
        // Swift's stable sort keeps tied rows in their original order.
        hits.sort { $0.score == $1.score ? $0.stamp > $1.stamp : $0.score > $1.score }
        return hits.map { hit in
            let row = rows[hit.index]
            if let detail = hit.detail { return row.withDetail(detail) }
            guard bang, case .launchApp(let app) = row.action else { return row }
            return LauncherRow(title: "\(app.name) — new window here", action: .newWindow(app),
                               haystack: row.haystack, recentKey: row.recentKey)
        }
    }
}
