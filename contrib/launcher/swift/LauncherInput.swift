/// While the search field has an active editor,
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

/// A permission prompt can outlive the launcher. Only a field that still
/// wants audio may start listening when the prompt closes.
enum VoicePermission: Equatable {
    case idle
    case pending(listen: Bool)

    var isWaiting: Bool { self == .pending(listen: true) }

    mutating func request(listen: Bool) -> Bool {
        let first = self == .idle
        self = .pending(listen: listen || isWaiting)
        return first
    }

    mutating func stop() {
        if isWaiting { self = .pending(listen: false) }
    }

    mutating func resolve() -> Bool {
        defer { self = .idle }
        return isWaiting
    }
}
