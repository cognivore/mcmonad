import MCWindowModel
import MCLog
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "CommandExecutor")

@MainActor
final class CommandExecutor {
    let hotkeyManager: HotkeyManager
    let displayManager: DisplayManager
    let socketServer: SocketServer
    private let desktop: (any Desktop)?

    /// Callback invoked with the list of windows produced by
    /// 'executeQueryWindows'. The owner uses it to enrol existing
    /// windows in subsystems that ordinarily only fire on
    /// SkyLight-observed creation (notably AXFocusTracker). Set
    /// from Main once the EventBridge that handles it is built.
    var onExistingWindowsEnumerated: (([WindowInfo]) -> Void)?

    private let spaceReveal = SpaceReveal()
    private let encoder = JSONEncoder()

    init(
        hotkeyManager: HotkeyManager,
        displayManager: DisplayManager,
        socketServer: SocketServer,
        desktop: (any Desktop)?
    ) {
        self.hotkeyManager = hotkeyManager
        self.displayManager = displayManager
        self.socketServer = socketServer
        self.desktop = desktop
    }

    func execute(_ command: IPCCommand) {
        switch command {
        case .setFrames(let frames):
            executeSetFrames(frames)
        case .focusWindow(let windowId, let pid):
            executeFocusWindow(windowId: windowId, pid: pid)
        case .queryWindows:
            executeQueryWindows()
        case .queryScreens:
            executeQueryScreens()
        case .registerHotkeys(let hotkeys):
            executeRegisterHotkeys(hotkeys)
        case .closeWindow(let windowId, let pid):
            executeCloseWindow(windowId: windowId, pid: pid)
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
            desktop?.execute(command)
        }
    }

    // MARK: - Command Implementations

    private func executeSetFrames(_ frames: [FrameAssignment]) {
        // Keep the legacy "CMD: set-frames count=N" line so prior log
        // analysis tools still grep cleanly. Detailed per-assignment
        // events come through FrameLog below.
        logStderr("CMD: set-frames count=\(frames.count)\n")
        for frame in frames { parking.placed(frame) }
        FrameLog.emit(source: .cmdSetFramesBegin, extra: "count=\(frames.count)")
        let skylight = SkyLight.shared

        // Resolve AX elements once. A window in native fullscreen keeps its
        // place in the brain's layout but is not written to: the layout is
        // what it comes back to.
        let resolved: [(FrameAssignment, AXUIElement)] = frames.compactMap { a in
            guard let ax = AXWindowService.findAXWindow(windowId: a.windowId, pid: a.pid) else {
                FrameLog.emit(source: .cmdAxResolveFail,
                              windowId: a.windowId, pid: a.pid, rect: a.frame)
                return nil
            }
            guard !AXWindowService.isFullscreen(ax) else {
                FrameLog.emit(source: .cmdFullscreenSkip,
                              windowId: a.windowId, pid: a.pid, rect: a.frame)
                return nil
            }
            return (a, ax)
        }

        // Keep the pre-move reading with its resolved AX element. Every
        // assignment uses the same arrangement, even across a display change.
        let screens = displayManager.currentScreens()
        let batch = resolved.map { a, ax in
            let current = skylight.getWindowBounds(a.windowId)
            FrameLog.emit(source: .preMove,
                          windowId: a.windowId, pid: a.pid, rect: current ?? a.frame,
                          tHash: TitleHash.hash(windowId: a.windowId, pid: a.pid),
                          result: current == nil ? "no-bounds" : nil,
                          extra: current == nil ? nil : "want=\(fmtRect(a.frame))")
            return (FramePlan(a, current: current, screens: screens), ax)
        }

        // Suppress AXEnhancedUserInterface on every involved app for the
        // duration of the writes AND the phase-5 readback. The hide path
        // already gets this via AXWindowService.setFrame; without it here,
        // a browser that has flipped the flag on (Chrome/LibreWolf do once
        // their a11y engine engages — a native-fullscreen round-trip is a
        // reliable trigger) has these tile/unpark writes acknowledged but
        // animated-and-dropped, wedging the window wherever it happens to
        // be: on top of every workspace, or lost as the 1px sliver in the
        // park corner.
        let suppressedEUI = AXWindowService.suppressEnhancedUserInterface(
            pids: Set(resolved.map { $0.0.pid })
        )
        defer { AXWindowService.restoreEnhancedUserInterface(suppressedEUI) }

        func writePosition(_ a: FrameAssignment, _ ax: AXUIElement, phase: Int, at origin: CGPoint) {
            var pos = origin
            if let v = AXValueCreate(.cgPoint, &pos) {
                let err = AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, v)
                FrameLog.emit(source: .cmdAxPos,
                              windowId: a.windowId, pid: a.pid,
                              rect: CGRect(origin: pos, size: a.frame.size),
                              tHash: TitleHash.hash(windowId: a.windowId, pid: a.pid),
                              result: err == .success ? "ok" : "err",
                              extra: "phase=\(phase) axStatus=\(err.rawValue)")
            }
        }

        func writeSize(_ a: FrameAssignment, _ ax: AXUIElement, phase: Int) {
            var size = CGSize(width: a.frame.width, height: a.frame.height)
            if let v = AXValueCreate(.cgSize, &size) {
                let err = AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, v)
                FrameLog.emit(source: .cmdAxSize,
                              windowId: a.windowId, pid: a.pid, rect: a.frame,
                              tHash: TitleHash.hash(windowId: a.windowId, pid: a.pid),
                              result: err == .success ? "ok" : "err",
                              extra: "phase=\(phase) axStatus=\(err.rawValue)")
            }
        }

        skylight.disableUpdate()
        FramePlan.forEachWrite(in: batch) { a, ax, phase, write in
            switch write {
            case .position(let point): writePosition(a, ax, phase: phase, at: point)
            case .size: writeSize(a, ax, phase: phase)
            }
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
        for (plan, _) in batch {
            let a = plan.assignment
            let tHash = TitleHash.hash(windowId: a.windowId, pid: a.pid)
            if let actual = skylight.getWindowBounds(a.windowId) {
                let dx = actual.origin.x - a.frame.origin.x
                let dy = actual.origin.y - a.frame.origin.y
                let dw = actual.width    - a.frame.width
                let dh = actual.height   - a.frame.height
                let obeyed = plan.matches(actual)
                FrameLog.emit(
                    source: .verified,
                    windowId: a.windowId, pid: a.pid, rect: actual,
                    tHash: tHash,
                    result: obeyed ? "obeyed" : "DEFIED",
                    extra: "want=\(fmtRect(a.frame)) "
                         + "delta=(\(fmtCoord(dx)),\(fmtCoord(dy)),"
                         + "\(fmtCoord(dw)),\(fmtCoord(dh)))"
                )
                if !obeyed {
                    // Not reported yet. This readback is synchronous, and
                    // an application that applies AX geometry on its own
                    // time (Gecko, anything animating) always fails it
                    // while being about to comply. The brain answers a
                    // report with a full relayout, so reporting here turns
                    // every such write into a second and third pass. The
                    // reading taken after the grace period is the one the
                    // brain is told about.
                    scheduleReverify(plan)
                }
            } else {
                FrameLog.emit(source: .verified,
                              windowId: a.windowId, pid: a.pid, rect: a.frame,
                              tHash: tHash,
                              result: "no-bounds")
            }
        }
    }

    private func fmtCoord(_ d: CGFloat) -> String {
        let s = String(format: "%.1f", Double(d))
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }

    private func fmtRect(_ r: CGRect) -> String {
        "(\(fmtCoord(r.origin.x)),\(fmtCoord(r.origin.y)),"
            + "\(fmtCoord(r.width)),\(fmtCoord(r.height)))"
    }

    /// A DEFIED verdict from the synchronous phase-5 readback is a false
    /// positive for apps that apply AX geometry writes asynchronously
    /// (Gecko once its a11y engine has engaged — even with
    /// AXEnhancedUserInterface suppressed around the write, the app
    /// processes the queued setter on its own time). Re-read once after a
    /// grace period and report that reading to the brain as a fact,
    /// whether or not the window settled: a settled reading closes any
    /// repair the brain has open, an unsettled one is what it acts on.
    /// The brain decides whether to re-send.
    private func scheduleReverify(_ plan: FramePlan) {
        let a = plan.assignment
        let watch = parking.watch(a)
        Task { @MainActor in
            defer { parking.finish(watch) }
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return }
            let wantStr = "want=\(fmtRect(a.frame)) graceMs=500"
            guard parking.isWatching(watch) else {
                FrameLog.emit(source: .reverified, windowId: a.windowId, pid: a.pid,
                              result: "superseded", extra: wantStr)
                return
            }
            guard let actual = SkyLightQuery.queryWindow(a.windowId) else {
                FrameLog.emit(source: .reverified, windowId: a.windowId, pid: a.pid,
                              result: "no-bounds", extra: wantStr)
                return
            }
            guard let event = plan.reverify(actual) else {
                FrameLog.emit(source: .reverified, windowId: a.windowId, pid: a.pid,
                              result: "different-window", extra: wantStr)
                return
            }
            FrameLog.emit(
                source: .reverified, windowId: a.windowId, pid: a.pid, rect: actual.frame,
                tHash: TitleHash.hash(windowId: a.windowId, pid: a.pid),
                result: plan.matches(actual.frame) ? "obeyed-late" : "still-defied",
                extra: wantStr
            )
            socketServer.send(event)
        }
    }

    private func executeFocusWindow(windowId: UInt32, pid: Int32) {
        FocusLog.emit(source: .cmdFocusWindow, windowId: windowId, pid: pid,
                      tHash: TitleHash.hash(windowId: windowId, pid: pid))
        WindowFocus.focusWindow(pid: pid, windowId: windowId)
    }

    /// Re-enumerations granted to a `query-windows` whose answer would
    /// be "no readable window at all", and the pause between them.
    ///
    /// The brain restores its saved layout against this one answer. On
    /// 2026-08-28 a daemon restarted while the display was asleep
    /// answered it with zero windows — the reconcile sweep found all 21
    /// two seconds later — and the brain (then) took the empty answer
    /// as proof that every saved window had died. The brain no longer
    /// draws that conclusion (it holds unconfirmed windows pending), but
    /// an answer that is empty while the desktop is not costs it a
    /// window-by-window rebuild over the following seconds, so a
    /// degenerate enumeration is retried a few times before it is sent.
    /// A genuinely empty desktop pays at most the full retry budget,
    /// once, at startup. Every attempt is logged as an `ENUM:` line so
    /// the next empty answer can be read off the log.
    private static let emptyEnumerationRetries = 3
    private static let emptyEnumerationRetryInterval: UInt64 = 250_000_000

    /// Everything SkyLight lists as a visible top-level window that AX
    /// can read, minus our own panels (the same exclusion the reconcile
    /// sweep applies). The SkyLight count comes back alongside so the
    /// caller can tell "the desktop is empty" from "AX answered for
    /// nothing".
    private func enumerateManageableWindows() -> (seen: Int, infos: [WindowInfo]) {
        let ownPid = getpid()
        let snapshots = SkyLightQuery.queryAllVisibleWindows()
            .filter { $0.pid != ownPid }
        var windowInfos: [WindowInfo] = []
        for snap in snapshots {
            if let info = AXWindowService.info(windowId: snap.windowId, pid: snap.pid) {
                windowInfos.append(info)
            }
            // If AX can't read the window, skip it — don't fabricate data
        }
        return (snapshots.count, windowInfos)
    }

    private func executeQueryWindows() {
        Task { @MainActor in
            var attempt = 0
            while true {
                attempt += 1
                let (seen, windowInfos) = enumerateManageableWindows()
                let retry = windowInfos.isEmpty
                    && attempt <= Self.emptyEnumerationRetries
                let verdict = retry ? "retry" : (windowInfos.isEmpty ? "empty" : "ok")
                logStderr("ENUM: attempt=\(attempt) skylight=\(seen) "
                      + "ax-ok=\(windowInfos.count) ax-fail=\(seen - windowInfos.count) "
                      + "result=\(verdict)\n")
                if retry {
                    try? await Task.sleep(nanoseconds: Self.emptyEnumerationRetryInterval)
                    continue
                }

                // Notify the owner BEFORE sending the response so the
                // EventBridge can register these windows (and start AX
                // focus tracking for their pids) by the time Haskell starts
                // emitting commands that depend on focus events.
                onExistingWindowsEnumerated?(windowInfos)

                let response = QueryWindowsResponse(windows: windowInfos)
                do {
                    let data = try encoder.encode(response)
                    socketServer.sendRaw(data)
                } catch {
                    logger.error("Failed to encode query-windows response: \(error)")
                }
                return
            }
        }
    }

    private func executeQueryScreens() {
        let screens = displayManager.currentScreens()
        let response = QueryScreensResponse(screens: screens)
        do {
            let data = try encoder.encode(response)
            socketServer.sendRaw(data)
        } catch {
            logger.error("Failed to encode query-screens response: \(error)")
        }
    }

    private func executeRegisterHotkeys(_ hotkeys: [HotkeySpec]) {
        hotkeyManager.register(hotkeys)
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
        let target = WindowTarget(observed: WindowFocus.frontmostFocusedWindow())
        if let target {
            FocusLog.emit(source: .cmdFocusWindow,
                          windowId: target.windowId, pid: target.pid,
                          tHash: TitleHash.hash(windowId: target.windowId, pid: target.pid),
                          extra: "via=queryFocusedWindow")
        } else {
            FocusLog.emit(source: .cmdFocusWindow,
                          result: "no-frontmost-focused-window")
        }
        socketServer.send(.focusedWindowQueryReply(id: id, target: target))
    }

    private func executeCloseWindow(windowId: UInt32, pid: Int32) {
        _ = AXWindowService.closeWindow(windowId: windowId, pid: pid)
    }

    private var parking = Parking()

    static let parkWatchDelays: [Duration] = [
        .milliseconds(150), .milliseconds(350), .seconds(1), .milliseconds(500)
    ]

    func retired(windowId: UInt32, pid: pid_t) {
        parking.retired(windowId, pid: pid)
    }

    /// Look again at windows just parked, and move those that came back to
    /// where coming back shows nothing (`fallbackParkOrigin`). macOS may pull
    /// a window hanging below its display up onto the one beside it some time
    /// after accepting the park, and reports no move when it does.
    private func watchParked(_ moved: [WindowSnapshot]) {
        guard !moved.isEmpty else { return }
        let watches = moved.map { parking.watch($0) }
        Task { @MainActor in
            defer { for watch in watches { parking.finish(watch) } }
            for wait in Self.parkWatchDelays {
                do { try await Task.sleep(for: wait) }
                catch { return }
                guard watches.contains(where: parking.isWatching) else { return }
                let screens = displayManager.currentScreens()
                let back = watches.compactMap { watch -> WindowSnapshot? in
                    guard parking.isWatching(watch),
                          let snap = SkyLightQuery.queryWindow(watch.windowId),
                          parking.returned(watch, observed: snap, screens: screens)
                    else { return nil }
                    return snap
                }
                park(back, screens: screens)
            }
        }
    }

    private func executeHideWindows(_ targets: [WindowTarget]) {
        logStderr("CMD: hide-windows ids=\(targets.map(\.windowId))\n")
        guard !targets.isEmpty else { return }
        for target in targets { parking.hiding(target.windowId, pid: target.pid) }
        let windows = targets.compactMap { $0.resolve(using: SkyLightQuery.queryWindow) }
        watchParked(park(windows, screens: displayManager.currentScreens()))
    }

    /// Keep a two-point corner on screen. AppKit can pull a fully hidden
    /// window back, and the sliver doubles as a drag handle if the daemon dies.
    /// AX resolves the original window number within its owner's process and
    /// skips native fullscreen. Never retarget a delayed park by number alone.
    @discardableResult
    private func park(_ windows: [WindowSnapshot], screens: [ScreenInfo]) -> [WindowSnapshot] {
        guard !windows.isEmpty else { return [] }
        var moved: [WindowSnapshot] = []
        // Batch the moves so the window server repaints once per switch.
        SkyLight.shared.disableUpdate()
        defer { SkyLight.shared.reenableUpdate() }
        for snap in windows {
            let wid = snap.windowId
            switch parking.plan(snap, screens: screens) {
            case .noScreen:
                FrameLog.emit(source: .cmdHideMove, windowId: wid, pid: snap.pid, result: "no-screen")
            case .alreadyParked:
                continue
            case .move(let target, let screen, let stray):
                let wrote = AXWindowService.setFrame(
                    target, windowId: wid, pid: snap.pid, currentHint: snap.frame
                )
                FrameLog.emit(source: .cmdHideMove,
                              windowId: wid, pid: snap.pid, rect: target,
                              tHash: TitleHash.hash(windowId: wid, pid: snap.pid),
                              result: wrote.rawValue,
                              extra: (stray ? "stray " : "") + "corner from=(\(fmtCoord(snap.frame.origin.x)),"
                                   + "\(fmtCoord(snap.frame.origin.y))) screen=\(fmtRect(screen))")
                if wrote == .ok { moved.append(snap) }
            }
        }
        return moved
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
            parking.shown(wid, pid: target.pid)
            guard let snap = target.resolve(using: SkyLightQuery.queryWindow) else { continue }
            let result = WindowFocus.raiseWindow(pid: snap.pid, windowId: wid)
            if result != "ok" {
                FrameLog.emit(source: .cmdShowRaise, windowId: wid, pid: snap.pid, result: result)
            }
        }
    }
}
