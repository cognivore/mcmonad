import MCLog
import AppKit

/// Goes to the macOS Space that shows what the user asked for.
///
/// mcmonad's workspaces all live on one desktop Space, and a native
/// fullscreen window has a Space of its own. Bringing an application to the
/// front with `_SLPSSetFrontProcessWithOptions` leaves the Space as it is, and
/// makes the activation that would have changed it do nothing. So a Space is
/// changed by activation alone, and the window focused once it is in view.
/// (Measured on macOS 27.3. `SLSManagedDisplaySetCurrentSpace` also leaves a
/// fullscreen Space, but the Dock is not told and cannot go back to it.)
@MainActor
final class SpaceReveal {
    /// An activation during a Space's animation is lost, so a step that did
    /// not take is tried again.
    private static let attempts = 4
    private static let pollNanoseconds: UInt64 = 30_000_000
    /// Longer than the slowest change measured (1.3 s).
    private static let pollsPerAttempt = 50

    private var going: Task<Void, Never>?

    /// The window whose activation takes macOS back to the desktop Space. One
    /// of our own works whichever application is in front, and also when the
    /// workspace asked for has no window to activate.
    private lazy var anchor: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2, height: 2),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone, .ignoresCycle]
        return window
    }()

    /// Show the window, or the desktop when there is none. A later request
    /// replaces one still under way.
    func reveal(_ window: (windowId: UInt32, pid: pid_t)?) {
        going?.cancel()
        going = Task { @MainActor in
            defer { if !Task.isCancelled { anchor.orderOut(nil) } }
            var moved = false
            for attempt in 1...Self.attempts {
                let shown = SkyLight.shared.shownSpaces()
                let step = Self.step(to: window, shown: shown)
                if step == .none {
                    if moved, let window {
                        WindowFocus.focusWindow(pid: window.pid, windowId: window.windowId)
                    }
                    return
                }
                logStderr("SPACE: step=\(step) wid=\(window.map { String($0.windowId) } ?? "-") "
                    + "shown=\(shown.map(\.id)) attempt=\(attempt)\n")
                switch step {
                case .none: return
                case .toDesktop:
                    anchor.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                case .toWindow:
                    guard let window else { return }
                    await activate(window.pid)
                }
                for _ in 0..<Self.pollsPerAttempt {
                    try? await Task.sleep(nanoseconds: Self.pollNanoseconds)
                    if Task.isCancelled { return }
                    if SkyLight.shared.shownSpaces() != shown { moved = true; break }
                }
            }
            if Self.step(to: window, shown: SkyLight.shared.shownSpaces()) == .none {
                if let window { WindowFocus.focusWindow(pid: window.pid, windowId: window.windowId) }
                return
            }
            logStderr("SPACE: gave up wid=\(window.map { String($0.windowId) } ?? "-") "
                + "shown=\(SkyLight.shared.shownSpaces().map(\.id))\n")
        }
    }

    /// Activating the application already in front changes nothing, so this
    /// one goes in front of it first.
    private func activate(_ pid: pid_t) async {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            anchor.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(nanoseconds: 5 * Self.pollNanoseconds)
            if Task.isCancelled { return }
        }
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    private static func step(to window: (windowId: UInt32, pid: pid_t)?, shown: [SpaceInfo]) -> SpaceStep {
        spaceStep(shown: shown, target: window.map { SkyLight.shared.spaceInfos(of: $0.windowId) })
    }
}
