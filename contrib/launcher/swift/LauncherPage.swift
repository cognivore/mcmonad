import Foundation
import MCAsk
import MCLater

enum LauncherMode: Int, CaseIterable {
    case command
    case window
    /// What was saved for later; only while the inbox is on.
    case later

    var placeholder: String {
        switch self {
        case .command: return "Run command or app…"
        case .window:  return "Search windows…"
        case .later:   return "Search what you saved, or type a note to save…"
        }
    }
    var label: String {
        switch self {
        case .command: return "Run"
        case .window:  return "Windows"
        case .later:   return "Later"
        }
    }
    var glyph: String {
        switch self {
        case .command: return "command"
        case .window:  return "macwindow"
        case .later:   return "tray.full"
        }
    }
    /// The next of `modes` (the ones available now) after this one.
    func next(among modes: [LauncherMode]) -> LauncherMode { step(1, among: modes) }
    func prev(among modes: [LauncherMode]) -> LauncherMode { step(-1, among: modes) }
    private func step(_ by: Int, among modes: [LauncherMode]) -> LauncherMode {
        guard let i = modes.firstIndex(of: self) else { return modes.first ?? self }
        return modes[(i + by + modes.count) % modes.count]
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

    var isQuestion: Bool {
        switch self {
        case .indexing, .asking, .answered, .summaries: return true
        case .browsing, .timerPrompt, .laterBead: return false
        }
    }

    var started: Date? {
        switch self {
        case .indexing(_, let start), .asking(_, _, let start): return start
        default: return nil
        }
    }

    mutating func passEnded(forced: Bool) -> AfterIndex? {
        guard forced, case .indexing(let next, _) = self else { return nil }
        self = .browsing
        return next
    }

    func heading(mode: LauncherMode) -> (glyph: String, placeholder: String, label: String) {
        switch self {
        case .timerPrompt: return ("timer", "Minutes — e.g. 15 check on agents", "Timer")
        case .indexing, .asking: return ("sparkles", "where is …", "Asking")
        case .answered, .summaries: return ("sparkles", "where is …", "Where is")
        case .laterBead: return (LauncherMode.later.glyph, "Type to search the inbox", LauncherMode.later.label)
        case .browsing: return (mode.glyph, mode.placeholder, mode.label)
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
            else { engine = Ask.Engine.allCases[0] }
            let seconds = Int(now.timeIntervalSince(start))
            return "asking \(engine.model) at \(engine.effort) effort · \(seconds) s · esc cancel"
        case .answered, .summaries: return "↩ select · esc back"
        case .laterBead: return "↩ select · esc back to the list"
        case .browsing:
            let ocr = mode == .window && screenDenied
                ? " · ⚠ screen index: grant Screen Recording to MCMonadCore.app" : ""
            let bang = mode == .command ? " · !app new window" : ""
            return "⇥ \(mode.next(among: availableModes).label) · ↩ select\(bang)\(voice) · esc cancel\(ocr)"
        }
    }
}
