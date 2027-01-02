import CoreGraphics
import MCWindowModel

/// What a desktop can ask the window server to do. Callbacks are scoped to
/// this run. The socket, hotkey registrations and AX observers stay private.
@MainActor
package struct WindowServices {
    package let send: @MainActor @Sendable (IPCEvent) -> Void
    package let displays: () -> [(AttachedDisplay, ScreenRole)]
    package let setRole: (String, ScreenRole) -> Void
    package let probe: () -> Void
    package let bounds: (WindowTarget) -> CGRect?
}

/// Optional desktop hook attached to a running window server. Both builds
/// decode the same command stream. The minimal build omits this hook.
@MainActor
package struct Desktop {
    package enum Event: Sendable {
        case command(DesktopCommand)
        case screensChanged
        case focusObserved
        case windowFocused(UInt32)
    }

    let isFocusEcho: @MainActor (Int32) -> Bool
    let receive: @MainActor (Event) -> Void

    package init(isFocusEcho: @escaping @MainActor (Int32) -> Bool,
                 receive: @escaping @MainActor (Event) -> Void) {
        self.isFocusEcho = isFocusEcho
        self.receive = receive
    }
}
