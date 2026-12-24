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
    let statusBarController: StatusBarController
    let overlayManager: OverlayManager

    /// Callback invoked with the list of windows produced by
    /// 'executeQueryWindows'. The owner uses it to enrol existing
    /// windows in subsystems that ordinarily only fire on
    /// SkyLight-observed creation (notably AXFocusTracker). Set
    /// from Main once the EventBridge that handles it is built.
    var onExistingWindowsEnumerated: (([WindowInfo]) -> Void)?

    /// Invoked when Haskell asks to open the fuzzy window-search dropdown
    /// (the legacy `show-window-picker` command). Wired in Main to open the
    /// Spotlight panel in window mode.
    var onShowWindowPicker: (() -> Void)?

    /// Invoked when Haskell asks to open the Spotlight launcher (the
    /// `show-spotlight` command), carrying the requested mode string
    /// ("command" or "window"). Wired in Main to the SpotlightController.
    var onShowSpotlight: ((String) -> Void)?

    /// Invoked when Haskell pushes the authoritative timer list (the
    /// `set-timers` command). Wired in Main to TimerController.setTimers.
    var onSetTimers: (([TimerSpec]) -> Void)?

    /// Invoked when Haskell turns the OCR screen index on or off (the
    /// `set-ocr-index` command). Wired in Main to ScreenIndex.setEnabled.
    var onSetOcrIndex: ((Bool) -> Void)?

    /// Links on their way to the browser (`set-link-browsers`, `open-link`).
    var linkRouter: LinkRouter?
    var workspaceControl: WorkspaceControl?

    private let spaceReveal = SpaceReveal()
    private let encoder = JSONEncoder()

    init(
        hotkeyManager: HotkeyManager,
        displayManager: DisplayManager,
        socketServer: SocketServer,
        statusBarController: StatusBarController,
        overlayManager: OverlayManager
    ) {
        self.hotkeyManager = hotkeyManager
        self.displayManager = displayManager
        self.socketServer = socketServer
        self.statusBarController = statusBarController
        self.overlayManager = overlayManager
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
        case .hideWindows(let windowIds):
            executeHideWindows(windowIds)
        case .showWindows(let windowIds):
            executeShowWindows(windowIds)
        case .setWorkspaceIndicator(let tag):
            statusBarController.updateWorkspace(tag)
        case .warpMouse(let x, let y):
            CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
        case .setDebugOverlays(let on):
            overlayManager.setEnabled(on)
        case .setOverlayState(let snapshot):
            overlayManager.apply(snapshot)
        case .queryFocusedWindow:
            executeQueryFocusedWindow()
        case .showWindowPicker:
            onShowWindowPicker?()
        case .showSpotlight(let mode):
            onShowSpotlight?(mode)
        case .setTimers(let timers):
            onSetTimers?(timers)
        case .setOcrIndex(let on):
            onSetOcrIndex?(on)
        case .setLinkBrowsers(let bundleIds):
            linkRouter?.setBrowsers(bundleIds)
        case .openLink(let id, let window, let quiet, let from, let workspace):
            linkRouter?.open(id: id, target: window, quiet: quiet, from: from, workspace: workspace)
        case .workspaceReply(let id, let reply, let from, let workspace):
            if let text = workspaceControl?.deliver(id, reply: reply, from: from, workspace: workspace) {
                linkRouter?.showPlacement(text)
            }
        case .ignoredAttributionReply(let screenFrame, let windowIds):
            IgnoredAttributionWaiters.shared.deliver(screenFrame: screenFrame, windowIds: windowIds)
        }
    }

    // MARK: - Command Implementations

    private func executeSetFrames(_ frames: [FrameAssignment]) {
        // Keep the legacy "CMD: set-frames count=N" line so prior log
        // analysis tools still grep cleanly. Detailed per-assignment
        // events come through FrameLog below.
        logStderr("CMD: set-frames count=\(frames.count)\n")
        hidden.subtract(frames.map(\.windowId))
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

        // Pre-move snapshot. If a window already lives at the hide
        // position (5128, 0) before this set-frames touches it, we'll
        // see it here — disambiguating "this set-frames bumped it"
        // from "it was pinned before we started".
        var preMoveBounds: [UInt32: CGRect] = [:]
        for (a, _) in resolved {
            let tHash = TitleHash.hash(windowId: a.windowId, pid: a.pid)
            if let preBounds = skylight.getWindowBounds(a.windowId) {
                preMoveBounds[a.windowId] = preBounds
                FrameLog.emit(source: .preMove,
                              windowId: a.windowId, pid: a.pid, rect: preBounds,
                              tHash: tHash,
                              extra: "want=\(fmtRect(a.frame))")
            } else {
                FrameLog.emit(source: .preMove,
                              windowId: a.windowId, pid: a.pid, rect: a.frame,
                              tHash: tHash,
                              result: "no-bounds")
            }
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

        // Growing windows move then size; others size then move. macOS clamps
        // size against the display the window is on when written.
        var growing: Set<UInt32> = []
        for (a, _) in resolved {
            if let cur = preMoveBounds[a.windowId],
               a.frame.width > cur.width + 0.5 || a.frame.height > cur.height + 0.5 {
                growing.insert(a.windowId)
            }
        }

        // A window that would arrive at its target still at its old size,
        // reaching onto another display, is resized at a staging point
        // first (see 'stagingOrigin'): position there, size, position,
        // size. It is never treated as growing, whose order would move it
        // to the target before any size write.
        let allScreens = displayManager.currentScreens()
        var staged: [UInt32: CGPoint] = [:]
        for (a, _) in resolved {
            guard let cur = preMoveBounds[a.windowId],
                  let screen = displayManager.screen(forFrame: a.frame)
            else { continue }
            let others = allScreens.map(\.frame).filter { $0 != screen.frame }
            if let origin = stagingOrigin(target: a.frame, current: cur.size,
                                          screen: screen.frame, others: others) {
                staged[a.windowId] = origin
                growing.remove(a.windowId)
            }
        }

        skylight.disableUpdate()

        func writePosition(_ a: FrameAssignment, _ ax: AXUIElement, phase: Int, at origin: CGPoint? = nil) {
            var pos = origin ?? CGPoint(x: a.frame.origin.x, y: a.frame.origin.y)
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

        // Phase 0: staged windows go to their staging point.
        for (a, ax) in resolved {
            if let origin = staged[a.windowId] {
                writePosition(a, ax, phase: 0, at: origin)
            }
        }

        // Phase 1: first write per window (move if growing, else size).
        for (a, ax) in resolved {
            if growing.contains(a.windowId) {
                writePosition(a, ax, phase: 1)
            } else {
                writeSize(a, ax, phase: 1)
            }
        }

        // Phase 2: second write per window (size if growing, else move).
        for (a, ax) in resolved {
            if growing.contains(a.windowId) {
                writeSize(a, ax, phase: 2)
            } else {
                writePosition(a, ax, phase: 2)
            }
        }

        // Phase 3: Set sizes again (fix any clamped during moves)
        for (a, ax) in resolved {
            writeSize(a, ax, phase: 3)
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
        for (a, _) in resolved {
            let tHash = TitleHash.hash(windowId: a.windowId, pid: a.pid)
            if let actual = skylight.getWindowBounds(a.windowId) {
                let dx = actual.origin.x - a.frame.origin.x
                let dy = actual.origin.y - a.frame.origin.y
                let dw = actual.width    - a.frame.width
                let dh = actual.height   - a.frame.height
                let obeyed = framesMatch(actual, a.frame)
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
                    scheduleReverify(windowId: a.windowId, pid: a.pid,
                                     want: a.frame)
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

    /// Whether two frames agree within 1.5px per component — round-trip
    /// through CGFloat / AXValue can introduce sub-pixel rounding noise.
    private func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) < 1.5 && abs(a.origin.y - b.origin.y) < 1.5
            && abs(a.width - b.width) < 1.5 && abs(a.height - b.height) < 1.5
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
    private func scheduleReverify(windowId: UInt32, pid: Int32, want: CGRect) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            let tHash = TitleHash.hash(windowId: windowId, pid: pid)
            let wantStr = "want=\(fmtRect(want)) graceMs=500"
            guard let actual = SkyLight.shared.getWindowBounds(windowId) else {
                FrameLog.emit(source: .reverified, windowId: windowId,
                              pid: pid, tHash: tHash, result: "no-bounds",
                              extra: wantStr)
                return
            }
            let obeyed = framesMatch(actual, want)
            FrameLog.emit(
                source: .reverified,
                windowId: windowId, pid: pid, rect: actual, tHash: tHash,
                result: obeyed ? "obeyed-late" : "still-defied",
                extra: wantStr
            )
            socketServer.send(.windowFrameDefied(
                windowId: windowId, pid: pid, want: want, frame: actual))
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
    private func executeQueryFocusedWindow() {
        guard let target = WindowFocus.frontmostFocusedWindow() else {
            FocusLog.emit(source: .cmdFocusWindow,
                          result: "no-frontmost-focused-window")
            socketServer.send(.focusedWindowQueryEmpty)
            return
        }
        FocusLog.emit(source: .cmdFocusWindow,
                      windowId: target.windowId, pid: target.pid,
                      tHash: TitleHash.hash(windowId: target.windowId, pid: target.pid),
                      extra: "via=queryFocusedWindow")
        socketServer.send(.focusedWindowQueryResponse(
            windowId: target.windowId, pid: target.pid
        ))
    }

    private func executeCloseWindow(windowId: UInt32, pid: Int32) {
        _ = AXWindowService.closeWindow(windowId: windowId, pid: pid)
    }

    /// Windows the brain last asked to hide, and has not placed or shown since.
    private var hidden: Set<UInt32> = []
    /// Windows that came back on screen by themselves after being parked.
    private var strays: Set<UInt32> = []

    /// Look again at windows just parked, and move those that came back to
    /// where coming back shows nothing (`fallbackParkOrigin`). macOS may pull
    /// a window hanging below its display up onto the one beside it some time
    /// after accepting the park, and reports no move when it does.
    private func watchParked(_ windowIds: [UInt32]) {
        guard !windowIds.isEmpty else { return }
        Task { @MainActor in
            for wait: UInt64 in [150, 350, 1000] {
                try? await Task.sleep(nanoseconds: wait * 1_000_000)
                let screens = displayManager.currentScreens()
                let back = windowIds.filter { wid in
                    hidden.contains(wid) && SkyLight.shared.getWindowBounds(wid)
                        .map { !isAlreadyParked($0, screens: screens) } ?? false
                }
                guard !back.isEmpty else { continue }
                strays.formUnion(back)
                park(back)
            }
        }
    }

    private func executeHideWindows(_ windowIds: [UInt32]) {
        logStderr("CMD: hide-windows ids=\(windowIds)\n")
        hidden.formUnion(windowIds)
        watchParked(park(windowIds))
    }

    /// Park the windows that are not parked yet. Returns those it moved.
    @discardableResult
    private func park(_ windowIds: [UInt32]) -> [UInt32] {
        guard !windowIds.isEmpty else { return [] }
        var moved: [UInt32] = []
        let allScreens = displayManager.currentScreens()

        // Park each window with one point of a bottom corner on screen and
        // the rest hanging off the side. The origin MUST stay inside the
        // display union: a window placed *fully* off-screen gets yanked
        // back on-screen by AppKit (a titled NSWindow "automatically
        // constrains itself to the screen") — that was the "Photoshop ghost
        // on an empty workspace" bug, caused by the old `screenMaxX + 100`
        // target. The surviving sliver doubles as a manual drag-handle if
        // the daemon dies. Mirrors AeroSpace's hideInCorner. SkyLight can't
        // move other apps' windows (permission); AX can, since we hold
        // Accessibility. Which corner, and why the window keeps its size,
        // is `parkOrigin`'s business.
        //
        // Batched the same way executeSetFrames batches its writes: without
        // this bracket, the window server composites and redraws after each
        // individual park move, so parking several windows for one switch
        // shows as that many separate repaints instead of one.
        SkyLight.shared.disableUpdate()
        for wid in windowIds {
            guard let snap = SkyLightQuery.queryWindow(wid) else {
                FrameLog.emit(source: .cmdHideMove, windowId: wid, result: "no-snap")
                continue
            }
            guard let screen = displayManager.screen(forFrame: snap.frame) else {
                FrameLog.emit(source: .cmdHideMove, windowId: wid, pid: snap.pid,
                              result: "no-screen")
                continue
            }
            let stray = strays.contains(wid)
            let corner = (stray ? fallbackParkOrigin(for: screen.frame, among: allScreens,
                                                     windowSize: snap.frame.size) : nil)
                ?? parkOrigin(for: screen.frame, among: allScreens, windowSize: snap.frame.size)
            // Already parked: skip the AX write — this makes hide
            // re-assertion idempotent-cheap, and the brain leans on that by
            // re-sending the full park list on every front-app change /
            // drift report to heal the silent bulk un-park macOS performs
            // on hidden windows during fullscreen Space transitions.
            // `isAlreadyParked` is a statement about every display, so it
            // holds whichever screen `screen(forFrame:)` resolved for a
            // frame that hangs almost entirely off its own.
            if isAlreadyParked(snap.frame, screens: allScreens) {
                continue
            }
            let target = CGRect(origin: corner, size: snap.frame.size)
            // A window in native fullscreen is not written to. macOS
            // refuses the move but reports one, the brain sees a hidden
            // window that is not parked and asks again: for as long as the
            // fullscreen Space is showing, every hidden window was
            // re-parked a hundred times a second.
            let wrote = AXWindowService.setFrame(
                target,
                windowId: wid,
                pid: snap.pid,
                currentHint: snap.frame
            )
            FrameLog.emit(source: .cmdHideMove,
                          windowId: wid, pid: snap.pid, rect: target,
                          tHash: TitleHash.hash(windowId: wid, pid: snap.pid),
                          result: wrote.rawValue,
                          extra: (stray ? "stray " : "") + "corner from=(\(fmtCoord(snap.frame.origin.x)),"
                               + "\(fmtCoord(snap.frame.origin.y))) "
                               + "screen=(\(fmtCoord(screen.frame.origin.x)),"
                               + "\(fmtCoord(screen.frame.origin.y)),"
                               + "\(fmtCoord(screen.frame.width)),"
                               + "\(fmtCoord(screen.frame.height)))")
            if wrote == .ok { moved.append(wid) }
        }
        SkyLight.shared.reenableUpdate()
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
    private func executeShowWindows(_ windowIds: [UInt32]) {
        logStderr("CMD: show-windows ids=\(windowIds)\n")
        hidden.subtract(windowIds)
        for wid in windowIds {
            guard let snap = SkyLightQuery.queryWindow(wid) else {
                FrameLog.emit(source: .cmdShowRaise, windowId: wid, result: "no-snap")
                continue
            }
            let result = WindowFocus.raiseWindow(pid: snap.pid, windowId: wid)
            if result != "ok" {
                FrameLog.emit(source: .cmdShowRaise, windowId: wid, pid: snap.pid, result: result)
            }
        }
    }
}
