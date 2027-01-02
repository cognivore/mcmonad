import AppKit
@preconcurrency import ApplicationServices
import MCLog
import MCWindowModel

extension WindowTarget {
    // Core Graphics may withhold a title. Accessibility can fill that
    // gap, but a different owner is evidence that the number was reused.
    func titleChange(
        describe: (UInt32) -> [String: Any]? = {
            (CGWindowListCopyWindowInfo(.optionIncludingWindow, $0) as? [[String: Any]])?.first
        },
        read: (UInt32, pid_t) -> AXBatch? = { AXWindowService().read([kAXTitleAttribute], windowId: $0, pid: $1) }
    ) -> IPCEvent? {
        if let record = describe(windowId) {
            guard WindowTarget(record: record) == self else { return nil }
            if let title = record[kCGWindowName as String] as? String {
                return .windowTitleChanged(windowId: windowId, pid: pid, title: title)
            }
        }
        return read(windowId, pid).map {
            .windowTitleChanged(windowId: windowId, pid: pid, title: $0[kAXTitleAttribute].string)
        }
    }
}

extension WindowServer {
    /// A restart must also recover readable windows already known to
    /// the brain, including those without a close button. Only live
    /// discovery applies the new-window filters and settling delay.
    func executeQueryWindows() {
        Task { @MainActor in
            let attempts = 4
            for attempt in 1...attempts {
                guard socketServer.isCurrent else { return }
                let snapshots = SkyLightQuery.clientWindows()
                let windows = snapshots.compactMap(AXWindowService().info)
                let retry = windows.isEmpty && attempt < attempts
                let verdict = retry ? "retry" : (windows.isEmpty ? "empty" : "ok")
                logStderr("ENUM: attempt=\(attempt) skylight=\(snapshots.count) "
                      + "ax-ok=\(windows.count) ax-fail=\(snapshots.count - windows.count) result=\(verdict)\n")
                if !retry {
                    // Enrol before the reply can trigger focus commands.
                    for info in windows { setOwner(info.pid, for: info.windowId) }
                    socketServer.send(.queryWindowsResponse(windows: windows))
                    return
                }
                // A sleeping display can transiently report no windows.
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
            }
        }
    }

    enum Activation: String { case workspace = "nsWorkspaceActivation", skyLight = "skylightBridge" }

    func activated(_ pid: pid_t, via source: Activation) {
        // Reporting our own panel would trigger focus repair and close it.
        guard pid != getpid() else { return }
        if source == .workspace { desktop?.receive(.focusObserved) }
        guard desktop?.isFocusEcho(pid) != true else { return }
        FocusLog.emit(source: .emitFrontAppChanged, pid: pid, extra: "via=\(source.rawValue)")
        socketServer.send(.frontAppChanged(pid: pid))
    }

    private func focused(_ id: UInt32, pid: pid_t) {
        desktop?.receive(.focusObserved)
        guard desktop?.isFocusEcho(pid) != true else { return }
        FocusLog.emit(source: .emitFocusedWindowChanged, windowId: id, pid: pid,
                      extra: "via=axFocusedWindowChanged")
        socketServer.send(.focusedWindowChanged(windowId: id, pid: pid))
        desktop?.receive(.windowFocused(id))
    }

    private func setOwner(_ owner: pid_t?, for id: UInt32) {
        admission.forget(id)
        if managed[id] != owner {
            TitleHash.invalidate(windowId: id)
            if let old = managed.target(id) {
                parking.retired(old)
                drag.retired(id, pid: old.pid)
            }
            if owner != nil {
                do { try SkyLight.shared.subscribe(to: id) }
                catch { logStderr("ADOPT: wid=\(id) cannot subscribe. Relying on periodic checks. \(error)\n") }
            }
        }
        for action in managed.setOwner(owner, for: id) {
            switch action {
            case .start(let pid):
                let tracker = AXFocusTracker(pid: pid) { [weak self] in self?.focused($0, pid: $1) }
                focusTrackers[pid] = tracker
                tracker.start()
            case .stop(let pid):
                focusTrackers.removeValue(forKey: pid)?.stop()
            }
        }
    }

    /// First retract lost windows, then offer any newly discovered ones.
    /// A reused ID must leave the old workspace before its new owner arrives.
    func reconcileWindows() {
        admission.beginSweep()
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

    /// Leaving a Space can be part of a fullscreen switch. A failed
    /// lookup never proves destruction. When a window is really gone
    /// tell the brain even if only its saved layout remembers the ID.
    private func handleDestroyed(_ id: UInt32, left: UInt64?, event: String) {
        switch SkyLightQuery.observe(id) {
        case .unavailable: return
        case .gone: break
        case .present(let snap):
            if let old = managed[id], old != snap.pid { break }
            let spaces = SkyLight.shared.spaces(of: id)
            if let left, spaces.contains(where: { $0 != left }) {
                logStderr("RECONCILE: ignore \(event) wid=\(id) reason=moved-space\n")
                return
            }
            guard let pid = managed[id] else { break }
            if AXWindowService.findAXWindow(windowId: id, pid: pid) != nil {
                logStderr("RECONCILE: ignore \(event) wid=\(id) reason=still-exists\n")
                return
            }
            logStderr("RECONCILE: destroyed wid=\(id) pid=\(pid) still exists, not listed "
                + "left=\(left.map(String.init) ?? "-") spaces=\(spaces)\n")
        }
        retire(id)
    }

    private func retire(_ id: UInt32, reason: ManagedWindows.Retirement? = nil) {
        if let reason, let pid = managed[id] {
            logStderr("RECONCILE: retire wid=\(id) pid=\(pid) reason=\(reason.rawValue)\n")
        }
        setOwner(nil, for: id)
        socketServer.send(.windowDestroyed(windowId: id))
    }

    private func adoptOrphanWindows() {
        let batch = AXWindowService()
        for snap in SkyLightQuery.clientWindows() {
            guard managed[snap.windowId] == nil, !admission.settling(snap) else { continue }
            guard admission.due(snap) else { continue }
            adoptWindow(snap, found: .bySweep, batch: batch)
        }
    }

    private enum Found { case appearing, bySweep }

    /// The event and sweep paths must agree on when an AX reading is final.
    private func adoptWindow(_ snap: WindowSnapshot, found: Found, reads: Int = 1,
                             batch: AXWindowService = AXWindowService()) {
        guard snap.pid != getpid() else { return }
        let reading = batch.info(snap)
        let info: WindowInfo
        switch admission.inspect(snap, reading, reads: reads) {
        case .deferred(let reason, let sweeps):
            if found == .appearing {
                logStderr("ADOPT: defer wid=\(snap.windowId) pid=\(snap.pid) reason=\(reason.rawValue) retrySweeps=\(sweeps)\n")
            }
            return
        case .reread(let ticket):
            readAgain(ticket, found: found, reads: reads)
            return
        case .accept(let window):
            info = window
        }
        logStderr(
            "ADOPT: wid=\(snap.windowId) pid=\(snap.pid) reads=\(reads) "
                + "standard=\(info.subrole == kAXStandardWindowSubrole as String) "
                + "dialog=\(info.isDialog) fixed=\(info.isFixedSize) "
                + "fullscreen=\(info.hasFullscreenButton)\n"
        )

        setOwner(snap.pid, for: snap.windowId)
        socketServer.send(.windowCreated(info))
        if case .bySweep = found, let target = managed.target(snap.windowId) {
            let digest = TitleHash.hash(target) { _, _ in info.title }
            // Should be rare. A run of these means windows are being lost
            // somewhere upstream and the sweep is papering over it.
            logStderr(
                "RECONCILE: adopt wid=\(snap.windowId) pid=\(snap.pid) "
                    + "tHash=\(digest)\n"
            )
        }
    }

    /// Read a window that has just appeared once more in a moment. A window
    /// that goes away meanwhile was never reported, and is not.
    private func readAgain(_ ticket: WindowAdmission.Ticket, found: Found, reads: Int) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: windowRereadNanoseconds)
            guard admission.take(ticket), !Task.isCancelled,
                  let snap = SkyLightQuery.queryWindow(ticket.id) else { return }
            adoptWindow(snap, found: found, reads: snap.pid == ticket.pid ? reads + 1 : 1)
        }
    }

    func receive(_ event: CGSWindowEvent) {
        switch event {
        case .created(let windowId, _):
            guard let snap = SkyLightQuery.queryWindow(windowId),
                  !admission.settling(snap), managed[windowId] != snap.pid else { break }
            if managed[windowId] != nil { retire(windowId, reason: .replaced) }
            adoptWindow(snap, found: .appearing)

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
            guard let target = managed.target(windowId), let snapshot = target.resolve() else {
                FrameLog.emit(source: .observed, windowId: windowId, result: "no-bounds")
                break
            }
            FrameLog.emit(source: .observed, windowId: windowId, pid: target.pid, rect: snapshot.frame,
                          tHash: TitleHash.hash(target))
            socketServer.send(.windowFrameChanged(windowId: windowId, frame: snapshot.frame))

        case .frontAppChanged(let pid):
            // Validate managed windows — catch closes that SkyLight missed
            validateWindows(during: .activation)
            activated(pid, via: .skyLight)

        case .titleChanged(let windowId):
            TitleHash.invalidate(windowId: windowId)
            if let event = managed.target(windowId)?.titleChange() { socketServer.send(event) }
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
            guard let window = managed.target(wid),
                  let frame = AXWindowService.readFrame(windowId: wid, pid: window.pid),
                  isAlreadyParked(frame, screens: screens),
                  let home = homeScreen(for: frame, among: screens)
            else { continue }
            AXWindowService.move(window, to: centeredFrame(of: frame.size, on: home.frame))
        }
    }
}
