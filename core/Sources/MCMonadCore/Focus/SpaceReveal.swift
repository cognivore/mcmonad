import MCLog
import AppKit
import MCWindowModel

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
    private var anchor: NSWindow?

    private func showDesktop() {
        if anchor == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2, height: 2),
                                  styleMask: .borderless, backing: .buffered, defer: true)
            window.alphaValue = 0.01
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.fullScreenNone, .ignoresCycle]
            anchor = window
        }
        anchor?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A later request replaces one still waiting for its first turn or
    /// for the animation. Only the current request can hide the anchor.
    func cancel() {
        going?.cancel()
        going = nil
        anchor?.orderOut(nil)
    }

    func reveal(_ window: WindowTarget?) {
        going?.cancel()
        going = Task { @MainActor in
            defer { if !Task.isCancelled { anchor?.orderOut(nil) } }
            var moved = false
            let id = window.map { String($0.windowId) } ?? "-"
            for attempt in 0...Self.attempts {
                guard !Task.isCancelled else { return }
                let shown = SkyLight.shared.shownSpaces()
                let step = spaceStep(shown: shown, target: window.map { SkyLight.shared.spaceInfos(of: $0.windowId) })
                if step == .none {
                    if let window, moved || attempt == Self.attempts { WindowFocus.focus(window) }
                    return
                }
                let spaces = shown.map(\.id)
                guard attempt < Self.attempts else {
                    logStderr("SPACE: gave up wid=\(id) shown=\(spaces)\n")
                    return
                }
                if let window, !window.isCurrent() {
                    logStderr("SPACE: cannot confirm owner of wid=\(id), skipping activation\n")
                    return
                }
                logStderr("SPACE: step=\(step) wid=\(id) shown=\(spaces) attempt=\(attempt + 1)\n")
                if step == .toDesktop {
                    showDesktop()
                } else if let window {
                    // Activating an app already in front does nothing.
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid {
                        showDesktop()
                        try? await Task.sleep(nanoseconds: 5 * Self.pollNanoseconds)
                        guard !Task.isCancelled, window.isCurrent() else { return }
                    }
                    NSRunningApplication(processIdentifier: window.pid)?.activate()
                }
                for _ in 0..<Self.pollsPerAttempt {
                    try? await Task.sleep(nanoseconds: Self.pollNanoseconds)
                    if Task.isCancelled { return }
                    if SkyLight.shared.shownSpaces() != shown { moved = true; break }
                }
            }
        }
    }
}
