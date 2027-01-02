import Foundation
import MCAsk
import MCLater
import MCNotice
import MCWindowModel

/// The action and text for one result. AppKit measures and styles only the rows it needs.
struct LauncherRow {
    enum Action {
        case launchApp(AppIndex.AppEntry)
        case newWindow(AppIndex.AppEntry)
        case timer(TimerCommand)
        case screenshot(ScreenshotCommand)
        case focusWindow(windowId: UInt32, pid: Int32)
        case whereIs(WhereIsQuery, reindex: Bool)
        case whatsUp(reindex: Bool)
        case viewWorkspace(tag: String)
        case setScreenRole(uuid: String, role: ScreenRole)
        case later(LaterAction, symbol: String)
        case startAwake(length: String)
        case stopAwake
        case hint
    }

    enum Icon: Hashable {
        case file(String), app(Int32), symbol(String)
    }

    struct Detail: Equatable {
        let text: String
        let ranges: [NSRange]

        init(_ text: String, ranges: [NSRange] = []) {
            self.text = text
            // AppKit addresses text in UTF-16. Subtraction also handles
            // NSNotFound and ranges whose upper bound would overflow.
            let count = text.utf16.count
            self.ranges = ranges.filter { $0.location >= 0 && $0.length >= 0 && $0.location <= count - $0.length }
        }
    }

    let title: String
    let action: Action
    let haystack: String
    let recentKey: String?
    let detail: Detail?

    init(title: String, action: Action, haystack: String = "", recentKey: String? = nil, detail: Detail? = nil) {
        self.title = title
        self.action = action
        self.haystack = haystack
        self.recentKey = recentKey
        self.detail = detail
    }

    var activatable: Bool {
        if case .hint = action { false } else { true }
    }

    var icon: Icon {
        switch action {
        case .launchApp(let app), .newWindow(let app): .file(app.url.path)
        case .focusWindow(_, let pid): .app(pid)
        case .timer: .symbol("timer")
        case .screenshot: .symbol("camera")
        case .whereIs, .whatsUp: .symbol("sparkles")
        case .viewWorkspace: .symbol("rectangle.3.group")
        case .setScreenRole: .symbol("display.2")
        case .later(_, let symbol): .symbol(symbol)
        case .startAwake, .stopAwake: .symbol("cup.and.saucer")
        case .hint: .symbol("info.circle")
        }
    }

    static func hint(_ text: String, detail: Detail? = nil) -> Self {
        Self(title: text, action: .hint, detail: detail)
    }

    static func window(_ entry: OverlaySnapshot.TaggedWindow) -> Self {
        let (window, tag) = entry
        let app = window.appName ?? "?"
        let title = window.title ?? ""
        let body = windowCaption(app: app, title: title)
        return Self(title: "\(body)   ·  \(tag)",
                    action: .focusWindow(windowId: window.windowId, pid: window.pid),
                    haystack: "\(app) \(title) \(tag)".lowercased(),
                    recentKey: RecentUse.window(window.windowId))
    }

    func withDetail(_ detail: Detail) -> Self {
        Self(title: title, action: action, haystack: haystack, recentKey: recentKey, detail: detail)
    }

    static func later(_ row: LaterRow) -> Self {
        Self(title: row.title, action: .later(row.action, symbol: row.symbol), haystack: row.haystack,
             detail: row.detail.map { Detail($0) })
    }

    @MainActor static func countdown(_ raw: String) -> Self {
        guard let value = Countdown(raw.trimmingCharacters(in: .whitespaces)) else {
            return .hint("Type minutes, e.g. “15 check on agents”")
        }
        return .timer(.start(value))
    }

    @MainActor static func timer(_ command: TimerCommand, input: LauncherQuery.Input = .field) -> Self {
        switch command {
        case .prompt:
            return Self(title: "Timer — set a countdown", action: .timer(command),
                        haystack: "timer countdown stopwatch alarm", recentKey: input == .field ? RecentUse.timer : nil)
        case .start(let countdown):
            let suffix = countdown.label.isEmpty ? "" : " — \(countdown.label)"
            let unit = countdown.minutes == 1 ? "minute" : "minutes"
            return Self(title: "Start \(countdown.minutes)-\(unit) timer\(suffix)",
                        action: .timer(command), haystack: "timer")
        }
    }

    @MainActor static func screenshot(_ command: ScreenshotCommand) -> Self {
        Self(title: command.title, action: .screenshot(command), haystack: "screenshot",
             recentKey: RecentUse.screenshot)
    }

    @MainActor static func whatsUp(enabled: Bool, reindex: Bool = false, input: LauncherQuery.Input = .field) -> Self {
        let title = enabled
            ? "What's up — workspace summaries · adds 15 min"
            : "What's up — start an hour from the mcmonad menu"
        return Self(title: title, action: .whatsUp(reindex: reindex),
                    haystack: "what's up whats up sup summary workspaces overview",
                    recentKey: input == .field ? RecentUse.whatsUp : nil)
    }
}
