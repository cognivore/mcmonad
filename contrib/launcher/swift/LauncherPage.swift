import Foundation
import MCAsk
import MCLater

enum LauncherMode: Int, CaseIterable {
    case command
    case window
    /// What was saved for later; only while the inbox is on.
    case later

    static func available(laterEnabled: Bool) -> [LauncherMode] {
        laterEnabled ? allCases : [.command, .window]
    }

    func resolved(laterEnabled: Bool) -> LauncherMode {
        self == .later && !laterEnabled ? .command : self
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
    case indexing(AfterIndex, started: Date)
    case asking(WindowQuestion, engine: Ask.Engine, started: Date)
    case answered
    case summaries
    case laterBead(BeadID, returnQuery: String)

    struct Search: Equatable {
        let mode: LauncherMode
        let query: String
    }

    struct Finished: Equatable {
        let question: WindowQuestion?
        let elapsed: Int
    }

    enum ToggleOutcome: Equatable {
        case show(LauncherMode, typing: String)
        case cancel
    }

    static let defaultEngine = Ask.Engine.allCases[0]

    var isQuestion: Bool {
        switch self {
        case .indexing, .asking, .answered, .summaries: return true
        case .browsing, .timerPrompt, .laterBead: return false
        }
    }

    var acceptsTyping: Bool { self == .browsing || self == .timerPrompt }

    func transcript(_ text: String, field: String) -> String? {
        // A punctuation-only final could otherwise run the most recent row.
        guard acceptsTyping, text.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return nil }
        return self == .browsing && field.hasPrefix("!") && !text.hasPrefix("!") ? "!" + text : text
    }

    var started: Date? {
        switch self {
        case .indexing(_, let start), .asking(_, _, let start): return start
        default: return nil
        }
    }

    /// The search to restore on Escape. No parent means close the panel.
    func parent(mode: LauncherMode, query: String) -> Search? {
        switch self {
        case .browsing: return nil
        case .timerPrompt: return Search(mode: mode, query: "")
        case .indexing, .asking, .answered, .summaries: return Search(mode: mode, query: query)
        case .laterBead(_, let saved): return Search(mode: .later, query: saved)
        }
    }

    /// Decide what a global toggle command does from the current panel state.
    func toggle(_ command: String, isOpen: Bool, mode: LauncherMode, query: String) -> ToggleOutcome {
        if command == "new-window" {
            if isOpen, self == .browsing, mode == .command {
                return query.hasPrefix("!") ? .cancel : .show(.command, typing: "!" + query)
            }
            return .show(.command, typing: "!")
        }
        let target: LauncherMode = switch command {
        case "window": .window
        case "later": .later
        default: .command
        }
        return isOpen && (self != .browsing || target == mode) ? .cancel : .show(target, typing: "")
    }

    mutating func passEnded(forced: Bool) -> AfterIndex? {
        guard forced, case .indexing(let next, _) = self else { return nil }
        self = .browsing
        return next
    }

    mutating func route(to engine: Ask.Engine) -> Bool {
        guard case .asking(let question, _, let start) = self else { return false }
        self = .asking(question, engine: engine, started: start)
        return true
    }

    func indexTimedOut(at now: Date, deadline: TimeInterval) -> Bool {
        guard case .indexing(_, let start) = self else { return false }
        return now.timeIntervalSince(start) >= deadline
    }

    mutating func finish(at now: Date) -> Finished? {
        guard let start = started else { return nil }
        let question: WindowQuestion?
        if case .asking(let current, _, _) = self { question = current } else { question = nil }
        self = .answered
        return Finished(question: question, elapsed: Int(now.timeIntervalSince(start)))
    }

    func heading(mode: LauncherMode) -> (glyph: String, placeholder: String, label: String) {
        switch self {
        case .timerPrompt: return ("timer", "Minutes — e.g. 15 check on agents", "Timer")
        case .indexing, .asking: return ("sparkles", "where is …", "Asking")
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
        case .indexing(_, let start), .asking(_, _, let start):
            let engine: Ask.Engine
            if case .asking(_, let current, _) = self { engine = current }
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
