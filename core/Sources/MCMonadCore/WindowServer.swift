import MCWindowModel
import AppKit
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "Main")

/// One owner for a window's lifetime, from native discovery to the last
/// placement retry. The optional desktop only sees WindowServices.
@MainActor
package final class WindowServer {
    let displayManager = DisplayManager()
    let socketServer = SocketServer()
    let focusTracker = AXFocusTracker()
    let hotkeyManager = HotkeyManager()
    let drag = MouseDragHandler()
    let spaceReveal = SpaceReveal()
    let desktop: (any Desktop)?

    var parking = Parking()
    var managed = ManagedWindows()
    var admission = WindowAdmission()
    var verificationFailure: SkyLightQuery.Failure?

    init(install: (WindowServices) -> (any Desktop)?) {
        desktop = install(WindowServices(
            send: { [weak socketServer] event in socketServer?.send(event) },
            displays: { [weak displayManager] in displayManager?.assignedDisplays() ?? [] },
            setRole: { [weak displayManager] uuid, role in displayManager?.assign(role, to: uuid) },
            probe: AXAccess.probe,
            bounds: { SkyLight.shared.getWindowBounds($0) }
        ))
    }

    package static func run(install: (WindowServices) -> (any Desktop)? = { _ in nil }) {
        logger.info("mcmonad-core starting")
        // A vanished reader must surface as a write failure.
        signal(SIGPIPE, SIG_IGN)
        AXAccess.require()
        _ = SkyLight.shared
        NSApplication.shared.setActivationPolicy(.accessory)
        WindowServer(install: install).serve()
    }

    private func serve() {
        socketServer.onCommand = { [weak self] in self?.execute($0) }
        socketServer.onClientConnected = { [weak self] in
            guard let self else { return }
            drag.cancel()
            logger.info("Haskell client connected — sending ready event")
            socketServer.send(.ready)
            socketServer.send(.screensChanged(screens: displayManager.currentScreens()))
        }
        socketServer.onClientDisconnected = { [weak self] in self?.disconnect() }
        hotkeyManager.onHotkeyPressed = { [weak self] in self?.socketServer.send(.hotkeyPressed(hotkeyId: $0)) }
        drag.onDragCompleted = { [weak self] id, pid, frame in
            self?.socketServer.send(.windowDragCompleted(windowId: id, pid: pid, frame: frame))
        }
        displayManager.onScreensChanged = { [weak self] screens in
            self?.socketServer.send(.screensChanged(screens: screens))
            self?.desktop?.screensChanged()
        }
        displayManager.startObserving()

        // AX distinguishes windows of the same application. NSWorkspace
        // also reports activations that SkyLight occasionally misses.
        AXFocusTracker.shared = focusTracker
        focusTracker.onFocusedWindowChanged = { [weak self] id, pid in
            guard let self else { return }
            desktop?.noteFocus()
            guard desktop?.isFocusEcho(of: pid) != true else { return }
            FocusLog.emit(source: .emitFocusedWindowChanged, windowId: id, pid: pid,
                          extra: "via=axFocusedWindowChanged")
            socketServer.send(.focusedWindowChanged(windowId: id, pid: pid))
            desktop?.focusedWindow(id)
        }
        let center = NSWorkspace.shared.notificationCenter
        let activation = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            FocusLog.emit(source: .nsWorkspaceActivation, pid: pid, extra: "appBundleId=\(app.bundleIdentifier ?? "-")")
            Task { @MainActor in self?.activated(pid, via: .workspace) }
        }

        let sweep = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconcileWindows() }
        }
        let termination = TerminationWatch { [weak self] in self?.restoreParkedWindows() }
        let events = SkyLightEventObserver.shared
        events.start(on: SkyLight.shared.getMainConnectionID(), receive: receive)
        defer {
            events.stop()
            sweep.invalidate()
            center.removeObserver(activation)
            displayManager.stopObserving()
            AXFocusTracker.shared = nil
            disconnect()
        }

        socketServer.start()
        logger.info("mcmonad-core fully initialized")
        let clicks = MouseTap(.clicks { [weak self] in self?.socketServer.send(.userMouseDown) })
        withExtendedLifetime(termination) {
            MouseTap(.drag(drag)).withInstalled {
                clicks.withInstalled { NSApplication.shared.run() }
            }
        }
    }

    private func disconnect() {
        spaceReveal.cancel()
        hotkeyManager.unregisterAll()
        drag.cancel()
    }
}
