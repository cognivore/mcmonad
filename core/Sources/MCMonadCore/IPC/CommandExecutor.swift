import MCWindowModel
import MCLog
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

extension WindowServer {
    func execute(_ command: IPCCommand) {
        switch command {
        case .setFrames(let frames):
            executeSetFrames(frames)
        case .focusWindow(let target):
            logFocus(target)
            WindowFocus.focus(target)
        case .queryWindows:
            executeQueryWindows()
        case .queryScreens:
            socketServer.send(.queryScreensResponse(screens: displayManager.currentScreens()))
        case .registerHotkeys(let hotkeys):
            hotkeyManager.register(hotkeys)
        case .closeWindow(let target):
            _ = AXWindowService.closeWindow(windowId: target.windowId, pid: target.pid)
        case .reveal(let window):
            spaceReveal.reveal(window)
        case .hideWindows(let targets):
            executeHideWindows(targets)
        case .showWindows(let targets):
            executeShowWindows(targets)
        case .warpMouse(let x, let y):
            CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
        case .queryFocusedWindow(let id):
            executeQueryFocusedWindow(id)
        case .desktop(let command):
            desktop?.receive(.command(command))
        }
    }

    // MARK: - Command Implementations

    private func executeSetFrames(_ frames: [FrameAssignment]) {
        // Keep the legacy "CMD: set-frames count=N" line so prior log
        // analysis tools still grep cleanly. Detailed per-assignment
        // events come through FrameLog below.
        logStderr("CMD: set-frames count=\(frames.count)\n")
        for frame in frames { parking.placed(frame.target) }
        FrameLog.emit(source: .cmdSetFramesBegin, extra: "count=\(frames.count)")
        let skylight = SkyLight.shared

        // Resolve AX elements once. A window in native fullscreen keeps its
        // place in the brain's layout but is not written to: the layout is
        // what it comes back to.
        let windows = AXWindowService()
        let resolved: [(FrameAssignment, AXUIElement)] = frames.compactMap { a in
            switch windows.lookup(windowId: a.windowId, pid: a.pid) {
            case .failure(let cause):
                FrameLog.emit(source: .cmdAxResolveFail, windowId: a.windowId, pid: a.pid,
                              rect: a.frame, result: AXAccess.classifyAXFailure(cause))
                scheduleReverify(a)
            case .success(let ax):
                if !AXWindowService.isFullscreen(ax) { return (a, ax) }
                FrameLog.emit(source: .cmdFullscreenSkip, windowId: a.windowId, pid: a.pid, rect: a.frame)
            }
            return nil
        }
        guard !resolved.isEmpty else { return }

        // Keep the pre-move reading with its resolved AX element. Every
        // assignment uses the same arrangement, even across a display change.
        let screens = displayManager.currentScreens()
        let batch = resolved.map { a, ax in
            let current = a.target.resolve()?.frame
            let digest = TitleHash.hash(a.target) { _, _ in ax.read(kAXTitleAttribute).string }
            FrameLog.emit(source: .preMove,
                          windowId: a.windowId, pid: a.pid, rect: current ?? a.frame,
                          tHash: digest,
                          result: current == nil ? "no-bounds" : nil,
                          extra: current == nil ? nil : "want=\(a.frame.compactDescription)")
            return (FramePlan(a, current: current, screens: screens), (element: ax, digest: digest))
        }

        // Suppress AXEnhancedUserInterface on every involved app for the
        // duration of the writes AND the phase-5 readback. The hide path
        // already gets this via AXWindowService.move; without it here,
        // a browser that has flipped the flag on (Chrome/LibreWolf do once
        // their a11y engine engages — a native-fullscreen round-trip is a
        // reliable trigger) has these tile/unpark writes acknowledged but
        // animated-and-dropped, wedging the window wherever it happens to
        // be: on top of every workspace, or lost as the 1px sliver in the
        // park corner.
        AXWindowService.withoutEnhancedUserInterface(pids: resolved.lazy.map { $0.0.pid }) {
            skylight.disableUpdate()
            FramePlan.forEachWrite(in: batch) { a, window, phase, write in
                guard let attribute = AXFrameAttribute(write, for: a.frame) else {
                    logStderr("AXValueCreate failed for wid=\(a.windowId) phase=\(phase)\n")
                    return
                }
                let status = attribute.apply(to: window.element)
                FrameLog.emit(source: attribute.source, windowId: a.windowId, pid: a.pid, rect: attribute.rect,
                              tHash: window.digest,
                              result: status == .success ? "ok" : "err",
                              extra: "phase=\(phase) axStatus=\(status.rawValue)")
            }

            // No raising here. Windows that have just come on screen are
            // raised by the show-windows command that follows, and the focused
            // window by focus-window. Raising every visible window on every
            // pass (as this once did, with AXRaise) moved keyboard focus
            // between an application's windows on different screens each time
            // anything was laid out.
            skylight.reenableUpdate()

            // Phase 5: deterministic readback. Independent of the SkyLight
            // observer (which is coalesced and silenced for moves inside the
            // disableUpdate bracket above). Tells us per assignment whether
            // the window actually ended up where we asked.
            for (plan, window) in batch {
                let a = plan.assignment
                let actual = a.target.resolve()?.frame
                let delta = actual.map(a.delta)
                FrameLog.emit(source: .verified, windowId: a.windowId, pid: a.pid, rect: actual ?? a.frame,
                              tHash: window.digest,
                              result: delta.map { $0.matches ? "obeyed" : "DEFIED" } ?? "no-bounds",
                              extra: delta.map { "want=\(a.frame.compactDescription) delta=\($0.compactDescription)" })
                if delta?.matches != true { scheduleReverify(a) }
            }
        }
    }

    /// Missing AX handles, missing bounds and asynchronous AX writes all
    /// leave us without a confirmed placement. Give the app one grace
    /// period. Only a fresh observation can spend the brain's retry budget.
    private func scheduleReverify(_ a: FrameAssignment) {
        let watch = parking.watch(a.target, .place)
        Task { @MainActor in
            defer { parking.finish(watch) }
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return }
            @MainActor func report(_ result: String, _ rect: CGRect? = nil) {
                FrameLog.emit(source: .reverified, windowId: a.windowId, pid: a.pid, rect: rect,
                              tHash: rect == nil ? nil : TitleHash.hash(a.target),
                              result: result, extra: "want=\(a.frame.compactDescription) graceMs=500")
            }
            guard socketServer.isCurrent, parking.current(watch) != nil else { return report("superseded") }
            guard case .present(let actual) = SkyLightQuery.observe(a.windowId) else { return report("no-bounds") }
            guard let event = a.reverify(actual) else {
                return report(a.target.matches(actual) ? "no-bounds" : "different-window")
            }
            guard !SkyLight.shared.spaceInfos(of: a.windowId).contains(where: \.isFullscreen)
            else { return report("fullscreen") }
            report(a.delta(actual.frame).matches ? "obeyed-late" : "still-defied", actual.frame)
            socketServer.send(event)
        }
    }

    private func logFocus(_ target: WindowTarget, extra: String? = nil) {
        FocusLog.emit(source: .cmdFocusWindow, windowId: target.windowId, pid: target.pid,
                      tHash: TitleHash.hash(target), extra: extra)
    }

    /// Answer a `query-focused-window` by reporting the window macOS
    /// currently considers focused: the frontmost application's AX focused
    /// window, mapped back to a CGWindowID via _AXUIElementGetWindow. This
    /// is the only reliable source after a Dock-icon click, where the
    /// activated app's focused window may sit on an off-screen workspace
    /// that mcmonad's StackSet focus never followed. When the focus can't
    /// be resolved the answer says so (no fabricated window): the brain
    /// pairs each answer with the caller that asked, so a query must never
    /// go unanswered.
    private func executeQueryFocusedWindow(_ id: FocusQueryID) {
        let target = WindowFocus.frontmostFocusedWindow()
        if let target {
            logFocus(target, extra: "via=queryFocusedWindow")
        } else {
            FocusLog.emit(source: .cmdFocusWindow,
                          result: "no-frontmost-focused-window")
        }
        socketServer.send(.focusedWindowQueryReply(id: id, target: target))
    }


    static let parkWatchDelays: [Duration] = [
        .milliseconds(150), .milliseconds(350), .seconds(1), .milliseconds(500)
    ]

    /// Look again at windows just parked, and move those that came back to
    /// where coming back shows nothing (`fallbackParkOrigin`). macOS may pull
    /// a window hanging below its display up onto the one beside it some time
    /// after accepting the park, and reports no move when it does.
    private func watchParked(_ toCheck: [WindowTarget]) {
        guard !toCheck.isEmpty else { return }
        let watches = toCheck.map { parking.watch($0, .park) }
        Task { @MainActor in
            defer { for watch in watches { parking.finish(watch) } }
            for wait in Self.parkWatchDelays {
                do { try await Task.sleep(for: wait) }
                catch { return }
                guard socketServer.isCurrent else { return }
                let pending = watches.compactMap(parking.current)
                guard !pending.isEmpty else { return }
                park(pending, screens: displayManager.currentScreens())
            }
        }
    }

    private func executeHideWindows(_ targets: [WindowTarget]) {
        logStderr("CMD: hide-windows ids=\(targets.map(\.windowId))\n")
        guard !targets.isEmpty else { return }
        for target in targets { parking.hiding(target) }
        watchParked(park(targets, screens: displayManager.currentScreens()))
    }

    /// Keep a two-point corner on screen. AppKit can pull a fully hidden
    /// window back, and the sliver doubles as a drag handle if the daemon dies.
    /// AX resolves the original window number within its owner's process and
    /// skips native fullscreen. Never retarget a delayed park by number alone.
    @discardableResult
    private func park(_ targets: [WindowTarget], screens: [ScreenInfo]) -> [WindowTarget] {
        let windows = targets.compactMap { target -> (WindowTarget, CGRect)? in
            guard let window = target.resolve(), window.isDocument else { return nil }
            return (target, window.frame)
        }
        guard !windows.isEmpty else { return [] }
        var toCheck: [WindowTarget] = []
        // Suspend updates only for a batch that actually needs a move.
        var suspended = false
        defer { if suspended { SkyLight.shared.reenableUpdate() } }
        for (window, frame) in windows {
            let wid = window.windowId
            switch parking.plan(window, from: frame, screens: screens) {
            case .noScreen:
                FrameLog.emit(source: .cmdHideMove, windowId: wid, pid: window.pid, result: "no-screen")
            case .alreadyParked:
                continue
            case .move(let target, let screen, let stray):
                if !suspended {
                    SkyLight.shared.disableUpdate()
                    suspended = true
                }
                let wrote = AXWindowService.move(window, to: target)
                FrameLog.emit(source: .cmdHideMove,
                              windowId: wid, pid: window.pid, rect: target,
                              tHash: TitleHash.hash(window),
                              result: wrote.rawValue,
                              extra: (stray ? "stray " : "") + "corner from=\(frame.origin.compactDescription)"
                                   + " screen=\(screen.compactDescription)")
                // An AX timeout can mean the app applied the write late.
                // Recheck the frame and owner before each bounded retry.
                switch wrote {
                case .ok, .err, .unresolved: toCheck.append(window)
                case .invalid, .fullscreen: break
                }
            }
        }
        return toCheck
    }

    /// Bring windows to the front, in the order given (the last ends up
    /// on top). The brain sends this after the set-frames that put a
    /// workspace's windows back on screen: tiled windows first, then every
    /// floating window in view, so floats stay above tiles.
    ///
    /// AXRaise is the only way to do it. A SkyLight order transaction on
    /// another application's window is accepted and does nothing (checked
    /// on macOS 26: the window list order is unchanged afterwards).
    private func executeShowWindows(_ targets: [WindowTarget]) {
        logStderr("CMD: show-windows ids=\(targets.map(\.windowId))\n")
        for target in targets {
            let wid = target.windowId
            parking.shown(target)
            guard let snap = target.resolve(), snap.isDocument else { continue }
            let result = WindowFocus.raiseWindow(pid: snap.pid, windowId: wid)
            if result != "ok" {
                FrameLog.emit(source: .cmdShowRaise, windowId: wid, pid: snap.pid, result: result)
            }
        }
    }
}
