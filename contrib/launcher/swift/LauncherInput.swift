import MCAsk
import MCLater

/// The event monitor runs outside the main actor. While the editor is active,
/// its text-command delegate owns all navigation except the microphone shortcut.
enum LauncherKey: Equatable {
    case toggleVoice
    case activate
    case cancel
    case move(LauncherSelection.Direction)
    case cycle(forward: Bool)

    init?(code: UInt16, command: Bool, shift: Bool, characters: String?, editing: Bool) {
        if command, characters?.lowercased() == "l" {
            self = .toggleVoice
            return
        }
        guard !editing else { return nil }
        switch code {
        case 36, 76: self = .activate
        case 53: self = .cancel
        case 125: self = .move(.down)
        case 126: self = .move(.up)
        case 48: self = .cycle(forward: !shift)
        default: return nil
        }
    }
}

/// A permission prompt can outlive the launcher. A grant starts dictation only
/// if the open field still wants it. Priming at startup never requests audio.
enum VoicePermission: Equatable {
    case unknown
    case pending(listen: Bool)
    case granted
    case denied

    enum Effect { case request, start, none }

    var isWaiting: Bool { self == .pending(listen: true) }

    mutating func request(listen: Bool) -> Effect {
        switch self {
        case .unknown:
            self = .pending(listen: listen)
            return .request
        case .pending:
            if listen { self = .pending(listen: true) }
            return .none
        case .granted: return listen ? .start : .none
        case .denied: return .none
        }
    }

    mutating func stop() {
        if case .pending = self { self = .pending(listen: false) }
    }

    mutating func resolve(granted: Bool) -> Bool {
        guard case .pending(let listen) = self else { return false }
        self = granted ? .granted : .denied
        return listen
    }
}

enum SpokenCommand {
    case submitTimer
    case whereIs(WhereIsQuery)
    case whatsUp
    case later(LaterAction)
    case timer(TimerCommand)
    case select

    init?(_ text: String, page: LauncherPage, laterEnabled: Bool) {
        switch page {
        case .timerPrompt:
            self = .submitTimer
        case .browsing:
            if let query = WhereIsQuery(text) {
                self = .whereIs(query)
            } else if WhatsUp.matches(text) {
                self = .whatsUp
            } else if laterEnabled, let words = LaterVerb.words(in: text) {
                self = .later(words.isEmpty ? .browse : .save(words))
            } else if let timer = TimerCommand(text) {
                self = .timer(timer)
            } else {
                self = .select
            }
        case .asking, .indexing, .answered, .summaries, .laterBead:
            // Never choose a bead action or a model answer by dictation.
            return nil
        }
    }
}
