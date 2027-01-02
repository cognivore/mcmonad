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

/// The desktop can be left out at link time. Both builds accept the same
/// command stream, so either can be paired with a user's compiled config.
@MainActor
package protocol Desktop: AnyObject, Sendable {
    func execute(_ command: DesktopCommand)
    func screensChanged()
    func noteFocus()
    func isFocusEcho(of pid: Int32) -> Bool
    func focusedWindow(_ windowId: UInt32)
}
