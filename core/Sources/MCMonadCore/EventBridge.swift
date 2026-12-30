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
    /// Window IDs we have reported as created but not yet destroyed.
    private var managedWindowIds: Set<UInt32> = []
    /// Reverse map for destroy/close events (which only carry wid).
    private var windowIdToPid: [UInt32: pid_t] = [:]
    /// Per-PID set of currently-managed window ids. Drives trackApp/
    /// untrackApp so the AX observer for an app exists exactly when at
    /// least one of its windows is managed.
    private var pidWindowIds: [pid_t: Set<UInt32>] = [:]
    /// Negative cache for `adoptOrphanWindows`: window id -> the sweep
    /// tick at which AX classification last rejected it.
    ///
    /// Without this the sweep would re-run a cross-process AX round-trip
    /// every 2s, forever, for every window that SkyLight considers
    /// visible but AX classifies as unmanageable (palettes, helper
    /// windows, anything without a close button) — of which a busy
    /// desktop has many. Entries are retried on a backoff rather than
    /// blacklisted permanently, because an AX read can fail transiently
    /// when the owning app is busy and a window that was genuinely
    /// unmanageable at one moment may not be at the next.
    private var rejectedWindowIds: [UInt32: Int] = [:]
    /// Windows that have just appeared and are being read again before
    /// they are reported (`shouldReadAgain`).
    private var settlingWindowIds: Set<UInt32> = []
    /// Monotonic sweep counter, the clock for `rejectedWindowIds`.
    private var sweepTick = 0
    /// Managed window id -> number of consecutive reconcile sweeps it has
    /// existed in the window server but failed the manage-eligibility
    /// filter. See `validateWindows`.
    private var ineligibleStreak: [UInt32: Int] = [:]

    /// Sweeps to wait before re-testing a window AX previously rejected.
    /// 15 ticks x 2s = ~30s, so the steady-state cost of a permanently
    /// unmanageable window is one AX call per 30s instead of one per 2s.
    private static let rejectRetryTicks = 15
    /// Upper bound on the negative cache. Purely a leak guard: entries
    /// are normally evicted when their window is destroyed.
    private static let rejectCacheCap = 1024
    /// Consecutive sweeps a managed window may exist-but-fail-eligibility
    /// before it is retired. A native fullscreen Space transition makes a
    /// live window fail eligibility for a fraction of a second (well under
    /// one 2s sweep); an app that hid its window instead of destroying it
    /// (Adobe's around-quit panels) fails it indefinitely. 5 x 2s = 10s
    /// cleanly separates the two: the transition never accrues a streak,
    /// the hidden window always crosses the threshold.
    private static let ineligibleRetireStreak = 5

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

    /// Bootstrap entry for windows that already existed when mcmonad-core
    /// started — every window that didn't come through a SkyLight
    /// 'created' event in this process. Without this, AX focus events
    /// never fire for those apps after a daemon restart and the
    /// cross-window focus-precision fix degrades to its PID-only
    /// fallback. Called by 'CommandExecutor.executeQueryWindows' just
    /// before the response is sent to Haskell.
    func bootstrapExistingWindow(windowId: UInt32, pid: pid_t) {
        addManagedWindow(windowId: windowId, pid: pid)
    }

    /// Register a managed window. Starts AX focus tracking for the PID on
    /// the first window of that PID.
    private func addManagedWindow(windowId: UInt32, pid: pid_t) {
        managedWindowIds.insert(windowId)
        windowIdToPid[windowId] = pid
        let wasEmpty = (pidWindowIds[pid]?.isEmpty ?? true)
        pidWindowIds[pid, default: []].insert(windowId)
        if wasEmpty {
            focusTracker.trackApp(pid: pid)
        }
    }

    /// Unregister a managed window. Stops AX focus tracking for the PID
    /// once the last window of that PID is gone.
    private func removeManagedWindow(windowId: UInt32) {
        managedWindowIds.remove(windowId)
        guard let pid = windowIdToPid.removeValue(forKey: windowId) else { return }
        if var wids = pidWindowIds[pid] {
            wids.remove(windowId)
            if wids.isEmpty {
                pidWindowIds.removeValue(forKey: pid)
                focusTracker.untrackApp(pid: pid)
            } else {
                pidWindowIds[pid] = wids
            }
        }
    }

    /// The periodic reconcile, run on a 2s timer from `main`.
    ///
    /// Two halves that must stay paired. `validateWindows` retires
    /// windows that are gone; `adoptOrphanWindows` picks up windows that
    /// exist and are manageable but that the brain has never been told
    /// about. Before the adopt half existed, *any* way of losing a
    /// window — a spurious destroy, a missed SkyLight 1325, an IPC write
    /// that landed while the brain was restarting — was permanent: the
    /// window stayed alive and on screen with nobody to park it. Now the
    /// worst case is a ~2s glitch.
    func reconcileWindows() {
        sweepTick &+= 1
        validateWindows()
        adoptOrphanWindows()
    }

    /// Retire managed windows that are gone, or that have persistently
    /// stopped being manageable.
    ///
    /// Two retirement reasons, separated by *time*, because no single
    /// SkyLight bit tells them apart:
    ///
    ///   `gone`  — the window server has no record at all. Retire at once.
    ///     `windowExists` is unfiltered on purpose: a live window mid
    ///     native-fullscreen transition transiently fails the eligibility
    ///     filter (visible attribute cleared, tags reshuffled), and the
    ///     old code — which used the *filtered* query as its liveness
    ///     test — retired those, orphaning them with no way back. That was
    ///     the "LibreWolf/Chrome as a background on every workspace" flood.
    ///
    ///   `hidden` — the record exists but the window has failed the
    ///     manage-eligibility filter for `ineligibleRetireStreak`
    ///     consecutive sweeps (~10s). Some apps hide a window instead of
    ///     destroying it (Adobe's around-quit Creative Cloud panels), so
    ///     it lingers forever, eligible for a layout tile it can never
    ///     fill — a ghost. A fullscreen transition never lasts a whole
    ///     2s sweep, so it never accrues a streak; a genuinely hidden
    ///     window always crosses the threshold. `windowExists` was too
    ///     permissive on its own; this is the missing upper bound.
    func validateWindows() {
        let screens = displayManager.currentScreens()
        // Snapshot: `retire` mutates `managedWindowIds`.
        for wid in Array(managedWindowIds) {
            if !SkyLightQuery.windowExists(wid) {
                retire(wid, reason: "gone")
                continue
            }
            // Present in the server. Is it still a manageable window?
            if SkyLightQuery.queryWindow(wid) != nil {
                ineligibleStreak.removeValue(forKey: wid)
                continue
            }
            // queryWindow's eligibility filter (visible attribute / tag
            // bits) can transiently fail for a window mcmonad has parked
            // off-screen to simulate a hidden workspace — an unrelated
            // app's own hide/show or Space churn can knock SkyLight's
            // bookkeeping around enough to do this for several seconds.
            // A parked window is never a mystery (mcmonad put it exactly
            // there), so confirm via the live AX frame — same ground
            // truth parking itself writes to, per restoreAllParkedWindows
            // — before trusting queryWindow's verdict.
            if let pid = windowIdToPid[wid],
               let frame = AXWindowService.readFrame(windowId: wid, pid: pid),
               isAlreadyParked(frame, screens: screens) {
                ineligibleStreak.removeValue(forKey: wid)
                continue
            }
            let streak = (ineligibleStreak[wid] ?? 0) + 1
            if streak >= Self.ineligibleRetireStreak {
                retire(wid, reason: "hidden")
            } else {
                ineligibleStreak[wid] = streak
            }
        }
    }

    /// What is known of a window that is reported destroyed.
    private enum DestroyVerdict {
        case gone
        /// Its owning app still lists it.
        case stillListed
        /// It left one Space and is on another.
        case movedSpace
    }

    /// Whether a window reported destroyed is. `left` is the Space it is
    /// reported to have left, when the report says.
    ///
    /// The report means that the window left that Space, which a window
    /// going into or out of native fullscreen does without dying. Its app
    /// is no help there: it does not list a window that is not on the
    /// active Space.
    ///
    /// Otherwise the window is alive only if it still exists AND its
    /// owning app still lists it via AX — `windowExists` alone can stay
    /// true for a window an app has already swapped out internally,
    /// leaving a dead id as a phantom layout slot for seconds otherwise.
    private func verdict(destroyed windowId: UInt32, left: UInt64?) -> DestroyVerdict {
        guard SkyLightQuery.windowExists(windowId) else { return .gone }
        let spaces = SkyLight.shared.spaces(of: windowId)
        if let left, spaces.contains(where: { $0 != left }) { return .movedSpace }
        guard let pid = windowIdToPid[windowId] else { return .gone }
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
        case .stillListed:
            logStderr("RECONCILE: ignore \(event) wid=\(windowId) reason=still-exists\n")
        case .movedSpace:
            logStderr("RECONCILE: ignore \(event) wid=\(windowId) reason=moved-space\n")
        case .gone:
            removeManagedWindow(windowId: windowId)
            rejectedWindowIds.removeValue(forKey: windowId)
            ineligibleStreak.removeValue(forKey: windowId)
            TitleHash.invalidate(windowId: windowId)
            socketServer.send(.windowDestroyed(windowId: windowId))
        }
    }

    /// Retract a managed window from the brain and clear its bookkeeping.
    private func retire(_ wid: UInt32, reason: String) {
        let pid = windowIdToPid[wid].map { String($0) } ?? "-"
        removeManagedWindow(windowId: wid)
        rejectedWindowIds.removeValue(forKey: wid)
        ineligibleStreak.removeValue(forKey: wid)
        socketServer.send(.windowDestroyed(windowId: wid))
        logStderr("RECONCILE: retire wid=\(wid) pid=\(pid) reason=\(reason)\n")
    }

    /// Report any manageable window the brain has never heard about.
    ///
    /// `managedWindowIds` is the dedupe key: it means "reported to the
    /// brain and not yet retracted", so a window the brain's manage hook
    /// deliberately ignored is still in it and is never re-offered. That
    /// is what stops this sweep from re-running the manage hook — and
    /// the whole layout pass behind it — every 2 seconds.
    func adoptOrphanWindows() {
        let ownPid = getpid()
        for snap in SkyLightQuery.queryAllVisibleWindows() {
            guard snap.pid != ownPid else { continue }
            guard !managedWindowIds.contains(snap.windowId),
                  !settlingWindowIds.contains(snap.windowId) else { continue }
            if let rejectedAt = rejectedWindowIds[snap.windowId],
               sweepTick - rejectedAt < Self.rejectRetryTicks {
                continue
            }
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
            noteRejected(snap.windowId)
            return
        }

        // Only manage windows that have a close button — this filters
        // out context menus, tooltips, popups, and other transient UI
        guard info.hasCloseButton else {
            noteRejected(snap.windowId)
            return
        }

        // System notification alerts pass the close-button test but are
        // transient UI all the same — never manage them.
        if let bundleId = info.bundleId,
           Self.systemUIBundleIds.contains(bundleId) {
            noteRejected(snap.windowId)
            return
        }

        if case .appearing(let readsBefore) = found {
            if shouldReadAgain(info, reads: readsBefore + 1) {
                readAgain(snap.windowId, reads: readsBefore + 1)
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

        rejectedWindowIds.removeValue(forKey: snap.windowId)
        _ = SkyLightEventObserver.shared.subscribeToWindows([snap.windowId])
        addManagedWindow(windowId: snap.windowId, pid: snap.pid)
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
    private func readAgain(_ windowId: UInt32, reads: Int) {
        settlingWindowIds.insert(windowId)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: windowRereadNanoseconds)
            settlingWindowIds.remove(windowId)
            guard !managedWindowIds.contains(windowId),
                  let snap = SkyLightQuery.queryWindow(windowId) else { return }
            adoptWindow(snap, found: .appearing(readsBefore: reads))
        }
    }

    /// Record an AX-classification rejection, evicting the oldest
    /// entries if the cache has grown past its cap.
    private func noteRejected(_ windowId: UInt32) {
        rejectedWindowIds[windowId] = sweepTick
        guard rejectedWindowIds.count > Self.rejectCacheCap else { return }
        let keep = rejectedWindowIds
            .sorted { $0.value > $1.value }
            .prefix(Self.rejectCacheCap)
            .map { ($0.key, $0.value) }
        rejectedWindowIds = Dictionary(uniqueKeysWithValues: keep)
    }

    func skyLightEventObserver(
        _: SkyLightEventObserver,
        didReceive event: CGSWindowEvent
    ) {
        switch event {
        case .created(let windowId, _):
            // A created notification can be spurious — SkyLight fires one
            // for a window that's already managed, most commonly around a
            // cross-screen AX move. Re-adopting it would re-run the manage
            // hook and a full layout pass for a window the brain already
            // knows about, so a window already in `managedWindowIds` is
            // left alone.
            guard !managedWindowIds.contains(windowId) else {
                logStderr("RECONCILE: ignore created wid=\(windowId) reason=already-managed\n")
                break
            }
            guard !settlingWindowIds.contains(windowId) else { break }
            if let snap = SkyLightQuery.queryWindow(windowId) {
                adoptWindow(snap, found: .appearing(readsBefore: 0))
            }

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
            validateWindows()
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
            guard let pid = windowIdToPid[windowId] else { break }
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
        for wid in managedWindowIds {
            // SkyLightQuery's cached frame can lag behind an AX-only move
            // (parking is done via AX, which SkyLight doesn't resync on) —
            // read the live AX frame instead, same ground truth parking
            // itself writes to.
            guard let pid = windowIdToPid[wid],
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
