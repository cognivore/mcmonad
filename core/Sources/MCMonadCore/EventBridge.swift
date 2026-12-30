import AppKit
@preconcurrency import ApplicationServices
import MCLog
import MCWindowModel

/// Bridges SkyLightEventObserver delegate events to the socket server.
@MainActor
final class EventBridge: SkyLightEventDelegate {
    let socketServer: SocketServer
    let focusTracker: AXFocusTracker
    let displayManager: DisplayManager
    private let isFocusEcho: (pid_t) -> Bool
    var onRetire: ((UInt32, pid_t) -> Void)?
    private var managed = ManagedWindows()
    private var verificationFailure: SkyLightQuery.Failure?

    // A busy app can fail AX classification. Retry after fifteen two-second
    // sweeps, sooner if the window ID belongs to a different process.
    private var rejected: [UInt32: (pid: pid_t, tick: UInt64)] = [:]
    private var settling: [UInt32: pid_t] = [:]
    private var sweepTick: UInt64 = 0
    private static let rejectRetryTicks: UInt64 = 15
    private static let rejectCacheCap = 1024

    /// System-UI processes whose windows must never be managed, even
    /// though they pass the close-button test. macOS notification alerts
    /// (UserNotificationCenter) are level-0 windows WITH close buttons —
    /// on 2026-07-24 they were being tiled 1146x1410 onto whatever
    /// workspace was current, focused, and then auto-dismissed seconds
    /// later, hijacking the layout and stealing focus on every system
    /// notification. Notification Center's banner daemon is included for
    /// completeness (its banners are normally filtered by level anyway).
    private static let systemUIBundleIds: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.notificationcenterui",
    ]

    init(socketServer: SocketServer, focusTracker: AXFocusTracker, displayManager: DisplayManager,
         isFocusEcho: @escaping (pid_t) -> Bool) {
        self.isFocusEcho = isFocusEcho
        self.socketServer = socketServer
        self.focusTracker = focusTracker
        self.displayManager = displayManager
    }

    /// A brain-only restart can enumerate a new owner for a reused ID.
    func bootstrapExistingWindow(windowId: UInt32, pid: pid_t) {
        setOwner(pid, for: windowId)
    }

    private func setOwner(_ owner: pid_t?, for id: UInt32) {
        rejected[id] = nil
        settling[id] = nil
        if managed[id] != owner {
            TitleHash.invalidate(windowId: id)
            if let old = managed[id] { onRetire?(id, old) }
        }
        for action in managed.setOwner(owner, for: id) {
            switch action {
            case .start(let pid): focusTracker.trackApp(pid: pid)
            case .stop(let pid): focusTracker.untrackApp(pid: pid)
            }
        }
    }

    /// First retract lost windows, then offer any newly discovered ones.
    /// A reused ID must leave the old workspace before its new owner arrives.
    func reconcileWindows() {
        sweepTick &+= 1
        validateWindows(during: .sweep)
        adoptOrphanWindows()
    }

    private func validateWindows(during check: ManagedWindows.Check) {
        let screens = check == .sweep ? displayManager.currentScreens() : []
        var failure: SkyLightQuery.Failure?
        for wid in managed.ids {
            let observation = SkyLightQuery.observe(wid)
            if case .unavailable(let reason) = observation { failure = failure ?? reason }
            let reason = managed.retirement(of: wid, after: observation, during: check) { pid in
                guard let frame = AXWindowService.readFrame(windowId: wid, pid: pid) else { return false }
                return isAlreadyParked(frame, screens: screens)
            }
            if let reason { retire(wid, reason: reason) }
        }
        if let failure, failure != verificationFailure {
            logStderr("RECONCILE: \(failure.rawValue). Retaining unverified windows until the next sweep.\n")
        }
        verificationFailure = failure
    }

    /// What is known of a window that is reported destroyed.
    private enum DestroyVerdict {
        case gone, unavailable
        /// Its owning app still lists it.
        case stillListed
        /// It left one Space and is on another.
        case movedSpace
    }

    // Leaving a Space can mean a switch to native fullscreen. Otherwise AX
    // can already have stopped listing a window SkyLight still knows about.
    private func verdict(destroyed windowId: UInt32, left: UInt64?) -> DestroyVerdict {
        switch SkyLightQuery.observe(windowId) {
        case .unavailable: return .unavailable
        case .gone: return .gone
        case .present(let snapshot):
            if let old = managed[windowId], old != snapshot.pid { return .gone }
        }
        let spaces = SkyLight.shared.spaces(of: windowId)
        if let left, spaces.contains(where: { $0 != left }) { return .movedSpace }
        guard let pid = managed[windowId] else { return .gone }
        if AXWindowService.findAXWindow(windowId: windowId, pid: pid) != nil { return .stillListed }
        // Retracted on the app's word alone. If the reconcile sweep adopts
        // it again, this is the line that says what it looked like.
        logStderr("RECONCILE: destroyed wid=\(windowId) pid=\(pid) still exists, not listed "
            + "left=\(left.map(String.init) ?? "-") spaces=\(spaces)\n")
        return .gone
    }

    /// A window was reported destroyed: retract it from the brain unless
    /// it is not. (Also one that is not managed here: the brain may be
    /// holding its place from before a restart.)
    private func handleDestroyed(_ windowId: UInt32, left: UInt64?, event: String) {
        switch verdict(destroyed: windowId, left: left) {
        case .unavailable:
            // A failed lookup cannot establish destruction. Retry on the next sweep.
            break
        case .stillListed:
            logStderr("RECONCILE: ignore \(event) wid=\(windowId) reason=still-exists\n")
        case .movedSpace:
            logStderr("RECONCILE: ignore \(event) wid=\(windowId) reason=moved-space\n")
        case .gone:
            setOwner(nil, for: windowId)
            socketServer.send(.windowDestroyed(windowId: windowId))
        }
    }

    private func retire(_ wid: UInt32, reason: ManagedWindows.Retirement) {
        guard let pid = managed[wid] else { return }
        setOwner(nil, for: wid)
        socketServer.send(.windowDestroyed(windowId: wid))
        logStderr("RECONCILE: retire wid=\(wid) pid=\(pid) reason=\(reason.rawValue)\n")
    }

    private func adoptOrphanWindows() {
        let ownPid = getpid()
        for snap in SkyLightQuery.queryAllVisibleWindows() {
            guard snap.pid != ownPid else { continue }
            guard managed[snap.windowId] == nil, settling[snap.windowId] != snap.pid else { continue }
            if let old = rejected[snap.windowId], old.pid == snap.pid,
               sweepTick &- old.tick < Self.rejectRetryTicks { continue }
            adoptWindow(snap, found: .bySweep)
        }
    }

    /// How a window to adopt was found.
    private enum Found {
        /// It has just appeared; how many times it has been read already.
        case appearing(readsBefore: Int)
        case bySweep
    }

    /// Classify a SkyLight snapshot with AX and, if it is manageable,
    /// register it and tell the brain. Shared by the SkyLight `created`
    /// event and the orphan sweep so both apply exactly the same filter.
    private func adoptWindow(_ snap: WindowSnapshot, found: Found) {
        // Never manage our own panels and overlays.
        guard snap.pid != getpid() else { return }

        guard let info = AXWindowService.info(
            windowId: snap.windowId,
            pid: snap.pid
        ) else {
            // Can't read AX info — menus, tooltips, or a busy app.
            noteRejected(snap)
            return
        }

        // Only manage windows that have a close button — this filters
        // out context menus, tooltips, popups, and other transient UI
        guard info.hasCloseButton else {
            noteRejected(snap)
            return
        }

        // System notification alerts pass the close-button test but are
        // transient UI all the same — never manage them.
        if let bundleId = info.bundleId,
           Self.systemUIBundleIds.contains(bundleId) {
            noteRejected(snap)
            return
        }

        if case .appearing(let readsBefore) = found {
            if shouldReadAgain(info, reads: readsBefore + 1) {
                readAgain(snap, reads: readsBefore + 1)
                return
            }
            // What the window's place was decided on, so that a window
            // wrongly floated can be read off the log.
            logStderr(
                "ADOPT: wid=\(snap.windowId) pid=\(snap.pid) reads=\(readsBefore + 1) "
                    + "standard=\(info.subrole == kAXStandardWindowSubrole as String) "
                    + "dialog=\(info.isDialog) fixed=\(info.isFixedSize) "
                    + "fullscreen=\(info.hasFullscreenButton)\n"
            )
        }

        _ = SkyLightEventObserver.shared.subscribeToWindows([snap.windowId])
        setOwner(snap.pid, for: snap.windowId)
        socketServer.send(.windowCreated(info))
        if case .bySweep = found {
            // Should be rare. A run of these means windows are being lost
            // somewhere upstream and the sweep is papering over it.
            logStderr(
                "RECONCILE: adopt wid=\(snap.windowId) pid=\(snap.pid) "
                    + "tHash=\(TitleHash.hash(windowId: snap.windowId, pid: snap.pid))\n"
            )
        }
    }

    /// Read a window that has just appeared once more in a moment. A window
    /// that goes away meanwhile was never reported, and is not.
    private func readAgain(_ previous: WindowSnapshot, reads: Int) {
        let id = previous.windowId
        settling[id] = previous.pid
        Task { @MainActor in
            do { try await Task.sleep(nanoseconds: windowRereadNanoseconds) }
            catch {
                if settling[id] == previous.pid { settling[id] = nil }
                return
            }
            guard settling[id] == previous.pid else { return }
            settling[id] = nil
            guard managed[id] == nil, let snap = SkyLightQuery.queryWindow(id) else { return }
            adoptWindow(snap, found: .appearing(readsBefore: snap.pid == previous.pid ? reads : 0))
        }
    }

    private func noteRejected(_ snapshot: WindowSnapshot) {
        rejected[snapshot.windowId] = (snapshot.pid, sweepTick)
        if rejected.count > Self.rejectCacheCap,
           let oldest = rejected.min(by: { $0.value.tick < $1.value.tick }) {
            rejected[oldest.key] = nil
        }
    }

    func skyLightEventObserver(
        _: SkyLightEventObserver,
        didReceive event: CGSWindowEvent
    ) {
        switch event {
        case .created(let windowId, _):
            guard let snap = SkyLightQuery.queryWindow(windowId),
                  settling[windowId] != snap.pid, managed[windowId] != snap.pid else { break }
            if managed[windowId] != nil { retire(windowId, reason: .replaced) }
            adoptWindow(snap, found: .appearing(readsBefore: 0))

        case .destroyed(let windowId, let spaceId):
            // A destroy notification can be spurious — SkyLight fires one
            // for a window that's still alive, around a cross-screen AX
            // move and whenever it changes Space. Trusting it blindly
            // means unmanaging a live window and telling the brain it's
            // gone, which the reconcile sweep then "fixes" a couple
            // seconds later by re-adopting it — a layout pass each way,
            // and focus sent elsewhere in between.
            handleDestroyed(windowId, left: spaceId, event: "destroyed")

        case .closed(let windowId):
            handleDestroyed(windowId, left: nil, event: "closed")

        case .frameChanged(let windowId):
            if let bounds = SkyLight.shared.getWindowBounds(windowId) {
                FrameLog.emit(source: .observed, windowId: windowId, rect: bounds,
                              tHash: TitleHash.hash(windowId: windowId))
                socketServer.send(.windowFrameChanged(windowId: windowId, frame: bounds))
            } else {
                FrameLog.emit(source: .observed, windowId: windowId,
                              tHash: TitleHash.hash(windowId: windowId),
                              result: "no-bounds")
            }

        case .frontAppChanged(let pid):
            // Validate managed windows — catch closes that SkyLight missed
            validateWindows(during: .activation)
            // Never report our OWN activation. mcmonad-core has no managed
            // windows, so the brain can't act on it usefully — and worse,
            // when the window-search panel takes key focus the core becomes
            // frontmost, the Haskell FocusIntent sees a divergence from the
            // window it last focused, and re-issues FocusWindow to push
            // focus back to that window. That steals key from the panel and
            // dismisses it ("blink then disappear"). Suppress at the source.
            guard pid != getpid(), !isFocusEcho(pid) else { break }
            FocusLog.emit(source: .emitFrontAppChanged, pid: pid,
                          extra: "via=skylightBridge")
            socketServer.send(.frontAppChanged(pid: pid))

        case .titleChanged(let windowId):
            TitleHash.invalidate(windowId: windowId)
            guard let pid = managed[windowId] else { break }
            if let title = SkyLight.shared.getWindowTitle(windowId) {
                socketServer.send(.windowTitleChanged(windowId: windowId, pid: pid, title: title))
            } else if let info = AXWindowService.info(windowId: windowId, pid: pid) {
                socketServer.send(.windowTitleChanged(windowId: windowId, pid: pid, title: info.title))
            }
        }
    }

    /// Puts every parked window back in the middle of its screen. Hidden
    /// workspaces are not macOS Spaces: their windows are parked almost
    /// entirely off screen (see 'executeHideWindows'), so a daemon that
    /// stops for good would otherwise leave them stranded there.
    ///
    /// Only windows that are parked right now are touched. A visible
    /// window is already where the user can reach it, and so is one that
    /// drifted back on screen, so there is nothing to rescue and moving
    /// it would only scramble the layout on every restart.
    ///
    /// Exception to Rule 1 (no window-placement decisions in core): this is
    /// an exit-time mitigation. It runs after mcmonad has stopped taking
    /// layout actions, so the brain is not involved and no frames are sent
    /// to it for this purpose.
    func restoreParkedWindows() {
        let screens = displayManager.currentScreens()
        guard !screens.isEmpty else { return }
        for wid in managed.ids {
            // SkyLightQuery's cached frame can lag behind an AX-only move
            // (parking is done via AX, which SkyLight doesn't resync on) —
            // read the live AX frame instead, same ground truth parking
            // itself writes to.
            guard let pid = managed[wid],
                  let frame = AXWindowService.readFrame(windowId: wid, pid: pid),
                  isAlreadyParked(frame, screens: screens),
                  let home = homeScreen(for: frame, among: screens)
            else { continue }
            AXWindowService.setFrame(
                centeredFrame(of: frame.size, on: home.frame),
                windowId: wid,
                pid: pid,
                currentHint: frame
            )
        }
    }
}
