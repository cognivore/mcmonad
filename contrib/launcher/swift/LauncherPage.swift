import Foundation
import MCAsk
import MCLater

/// The raw values are the show-spotlight mode names on the wire.
enum LauncherMode: String, CaseIterable {
    case command
    case window
    /// What was saved for later; only while the inbox is on.
    case later

    static func available(laterEnabled: Bool) -> [LauncherMode] {
        laterEnabled ? allCases : [.command, .window]
    }

    var heading: (glyph: String, placeholder: String, label: String) {
        switch self {
        case .command: return ("command", "Run command or app…", "Run")
        case .window:  return ("macwindow", "Search windows…", "Windows")
        case .later:   return ("tray.full", "Search what you saved, or type a note to save…", "Later")
        }
    }

    /// The adjacent mode among `modes` (the ones available now).
    func step(forward: Bool, among modes: [LauncherMode]) -> LauncherMode {
        guard let i = modes.firstIndex(of: self) else { return modes.first ?? self }
        return modes[(i + (forward ? 1 : -1) + modes.count) % modes.count]
    }
}

/// The only work a forced index pass can resume. A cloud search reaches
/// this point only after the user approves the one-shot prompt.
enum AfterIndex: Equatable {
    case whereIs(ApprovedQuestion)
    case whatsUp(MonitoringBurst)
}

/// Leaving a page also discards its continuation, answer context or return query.
enum LauncherPage: Equatable {
    case browsing
    case timerPrompt
    case progress(Step, started: Date)
    case answered
    case summaries
    case laterBead(BeadID, returning: Search = .init(.later))

    enum Step: Equatable {
        case indexing(AfterIndex)
        case asking(WindowQuestion, engine: Ask.Engine = LauncherPage.defaultEngine)
    }

    /// Carry the origin through navigation. Restoring a spoken query as typed
    /// can turn a browse into a save, or request a fresh screen pass.
    struct Search: Equatable {
        let mode: LauncherMode
        let query: String
        let input: LauncherQuery.Input

        init(_ mode: LauncherMode, _ query: String = "", input: LauncherQuery.Input = .field) {
            self.mode = mode
            self.query = query
            self.input = input
        }

        func resolved(in available: [LauncherMode]) -> Self {
            available.contains(mode) ? self : Self(.command, query, input: input)
        }
    }

    struct Finished: Equatable {
        let question: WindowQuestion?
        let elapsed: Int
    }

    private static let defaultEngine = Ask.Engine.allCases[0]

    var acceptsTyping: Bool { self == .browsing || self == .timerPrompt }

    func transcript(_ text: String, field: String) -> String? {
        // A punctuation-only final could otherwise run the most recent row.
        guard acceptsTyping, text.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return nil }
        return self == .browsing && field.hasPrefix("!") && !text.hasPrefix("!") ? "!" + text : text
    }

    /// Escape closes a page without a parent. Returning from a question
    /// leaves the live editor and its typed or spoken origin in place.
    func parent(in mode: LauncherMode) -> (replacement: Search?, refocus: Bool)? {
        switch self {
        case .browsing: nil
        case .timerPrompt: (replacement: Search(mode), refocus: false)
        case .progress, .answered, .summaries: (replacement: nil, refocus: true)
        case .laterBead(_, let saved): (replacement: saved, refocus: true)
        }
    }

    /// The search to show on a global shortcut. No replacement means cancel.
    func toggle(_ command: String, current: Search?) -> Search? {
        if command == "new-window" {
            guard let current, self == .browsing, current.mode == .command else {
                return Search(.command, "!")
            }
            guard !current.query.hasPrefix("!") else { return nil }
            return Search(.command, "!" + current.query, input: current.input)
        }
        let target = LauncherMode(rawValue: command) ?? .command
        if let current, self != .browsing || target == current.mode { return nil }
        return Search(target)
    }

    mutating func passEnded(forced: Bool) -> AfterIndex? {
        guard forced, case .progress(.indexing(let next), _) = self else { return nil }
        self = .browsing
        return next
    }

    mutating func route(to engine: Ask.Engine) -> Bool {
        guard case .progress(.asking(let question, _), let start) = self else { return false }
        self = .progress(.asking(question, engine: engine), started: start)
        return true
    }

    func indexTimedOut(at now: Date, deadline: TimeInterval) -> Bool {
        guard case .progress(.indexing, let start) = self else { return false }
        return now.timeIntervalSince(start) >= deadline
    }

    mutating func finish(at now: Date) -> Finished? {
        guard case .progress(let step, let start) = self else { return nil }
        let question: WindowQuestion?
        if case .asking(let current, _) = step { question = current } else { question = nil }
        self = .answered
        return Finished(question: question, elapsed: Int(now.timeIntervalSince(start)))
    }

    func heading(mode: LauncherMode) -> (glyph: String, placeholder: String, label: String) {
        switch self {
        case .timerPrompt: return ("timer", "Minutes — e.g. 15 check on agents", "Timer")
        case .progress: return ("sparkles", "where is …", "Asking")
        case .answered, .summaries: return ("sparkles", "where is …", "Where is")
        case .laterBead: return (LauncherMode.later.heading.glyph, "Type to search the inbox", LauncherMode.later.heading.label)
        case .browsing: return mode.heading
        }
    }

    func hint(mode: LauncherMode, availableModes: [LauncherMode], voiceDenied: Bool,
              listening: Bool, screenDenied: Bool, now: Date) -> String {
        let voice = voiceDenied ? "" : (listening ? " · 🎙 listening (type to switch)" : " · ⌘L voice")
        switch self {
        case .timerPrompt: return "↩ start · ⇥ back\(voice) · esc cancel"
        case .progress(let step, let start):
            let engine: Ask.Engine
            if case .asking(_, let current) = step { engine = current }
            else { engine = Self.defaultEngine }
            let seconds = Int(now.timeIntervalSince(start))
            return "asking \(engine.model) at \(engine.effort) effort · \(seconds) s · esc cancel"
        case .answered, .summaries: return "↩ select · esc back"
        case .laterBead: return "↩ select · esc back to the list"
        case .browsing:
            let ocr = mode == .window && screenDenied
                ? " · ⚠ screen index: grant Screen Recording to MCMonadCore.app" : ""
            let bang = mode == .command ? " · !app new window" : ""
            let nextLabel = mode.step(forward: true, among: availableModes).heading.label
            return "⇥ \(nextLabel) · ↩ select\(bang)\(voice) · esc cancel\(ocr)"
        }
    }
}
