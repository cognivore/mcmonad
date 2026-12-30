import MCWindowModel
import AppKit
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "Main")

@MainActor
package enum WindowServer {
    package static func run(install: (WindowServices) -> (any Desktop)? = { _ in nil }) {
        logger.info("mcmonad-core starting")

        // Writing to a socket or pipe whose reader has gone raises SIGPIPE,
        // whose default action ends the process. The brain exiting between
        // two events, or the model CLI exiting before it has read its
        // prompt, must surface as a failed write and nothing more.
        signal(SIGPIPE, SIG_IGN)

        AXAccess.require()
        _ = SkyLight.shared
        NSApplication.shared.setActivationPolicy(.accessory)

        let hotkeyManager = HotkeyManager()
        let displayManager = DisplayManager()
        let socketServer = SocketServer()
        let desktop = install(WindowServices(
            send: { [weak socketServer] event in socketServer?.send(event) },
            displays: { [weak displayManager] in displayManager?.assignedDisplays() ?? [] },
            setRole: { [weak displayManager] uuid, role in displayManager?.assign(role, to: uuid) },
            probe: AXAccess.probe,
            bounds: { SkyLight.shared.getWindowBounds($0) }
        ))
        let executor = CommandExecutor(
            hotkeyManager: hotkeyManager,
            displayManager: displayManager,
            socketServer: socketServer,
            desktop: desktop
        )

        // Route commands from socket to executor
        socketServer.onCommand = { [weak executor] command in
            executor?.execute(command)
        }

        // Wire AXFocusTracker — gives us per-window focus events from AX,
        // which carry the actual focused windowId (unlike SkyLight 1508 and
        // NSWorkspace activation, which only know the app PID). Without
        // this, multi-window apps (browsers, etc.) collapse to "focus the
        // first window of this PID" when the user clicks any of them.
        let focusTracker = AXFocusTracker()
        AXFocusTracker.shared = focusTracker
        focusTracker.onFocusedWindowChanged = { [weak socketServer, weak desktop] windowId, pid in
            desktop?.noteFocus()
            // Not the user's doing: a link was passed on without them.
            if desktop?.isFocusEcho(of: pid) == true { return }
            FocusLog.emit(source: .emitFocusedWindowChanged,
                          windowId: windowId, pid: pid,
                          extra: "via=axFocusedWindowChanged")
            // The brain decides whether the window lives on a hidden workspace
            // and switches to it; Swift only reports the AX focus event.
            socketServer?.send(.focusedWindowChanged(windowId: windowId, pid: pid))
            // Recency for the launcher's lists.
            desktop?.focusedWindow(windowId)
        }

        // Wire SkyLightEventObserver (singleton, delegate-based) to socket
        let eventBridge = EventBridge(
            socketServer: socketServer, focusTracker: focusTracker, displayManager: displayManager,
            isFocusEcho: { [weak desktop] pid in desktop?.isFocusEcho(of: pid) == true }
        )
        eventBridge.onRetire = { [weak executor] id, pid in
            executor?.retired(windowId: id, pid: pid)
        }
        let eventObserver = SkyLightEventObserver.shared
        eventObserver.delegate = eventBridge

        let terminationWatch = TerminationWatch { [weak eventBridge] in
            eventBridge?.restoreParkedWindows()
        }

        // Bootstrap existing-at-startup windows into the event bridge so
        // their pids enrol AXFocusTracker. SkyLight 'created' only fires
        // for windows born after the observer started, so a daemon
        // restart needs this fallback path through QueryWindows.
        executor.onExistingWindowsEnumerated = { [weak eventBridge] windowInfos in
            guard let eventBridge else { return }
            for info in windowInfos {
                eventBridge.bootstrapExistingWindow(windowId: info.windowId, pid: info.pid)
            }
        }

        // Wire hotkey callbacks to socket events
        hotkeyManager.onHotkeyPressed = { hotkeyId in
            socketServer.send(.hotkeyPressed(hotkeyId: hotkeyId))
        }

        // Wire display change callbacks to socket events
        displayManager.onScreensChanged = { [weak desktop] screens in
            socketServer.send(.screensChanged(screens: screens))
            // The connected-screen count just changed; redraw with
            // whatever snapshot is cached now (Haskell's own screens-
            // changed-triggered snapshot will correct it moments later).
            desktop?.screensChanged()
        }
        displayManager.startObserving()

        // App activation via NSWorkspace (reliable, unlike SkyLight 1508)
        let workspace = NSWorkspace.shared
        workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            FocusLog.emit(source: .nsWorkspaceActivation, pid: pid,
                          extra: "appBundleId=\(app.bundleIdentifier ?? "-")")
            // Ignore our own activation — see the matching guard in
            // EventBridge.frontAppChanged for why (window-search panel
            // would otherwise be dismissed by the focus push-back).
            guard pid != getpid() else { return }
            Task { @MainActor in
                desktop?.noteFocus()
                if desktop?.isFocusEcho(of: pid) == true { return }
                FocusLog.emit(source: .emitFrontAppChanged, pid: pid,
                              extra: "via=nsWorkspaceActivation")
                socketServer.send(.frontAppChanged(pid: pid))
            }
        }

        // On client connection: send Ready + current screens
        socketServer.onClientConnected = { [weak socketServer, weak displayManager] in
            guard let socketServer, let displayManager else { return }
            logger.info("Haskell client connected — sending ready event")
            socketServer.send(.ready)

            let screens = displayManager.currentScreens()
            socketServer.send(.screensChanged(screens: screens))
        }

        // Option+mouse drag: move (LMB) and resize (RMB) windows
        let dragHandler = MouseDragHandler()
        dragHandler.onDragCompleted = { windowId, pid, frame in
            socketServer.send(.windowDragCompleted(
                windowId: windowId, pid: pid, frame: frame
            ))
        }
        dragHandler.start()

        // Global mouse-down monitor: surfaces a 'user has just clicked'
        // signal to the Haskell side so it can disarm 'focusIntent' and
        // honour the AX/NSWorkspace event that follows the click. See
        // 'MouseDownMonitor.swift' for the full rationale.
        let mouseDownMonitor = MouseDownMonitor()
        mouseDownMonitor.onUserMouseDown = { [weak socketServer] in
            socketServer?.send(.userMouseDown)
        }
        mouseDownMonitor.start()

        // Periodic reconcile — retires windows that vanished without
        // firing SkyLight 804/1326 (e.g. quickly closed system dialogs),
        // and adopts manageable windows the brain was never told about.
        // Runs every 2 seconds on the main run loop.
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            Task { @MainActor in
                eventBridge.reconcileWindows()
            }
        }

        // Start event observer
        eventObserver.start()

        // Start socket server (accept loop runs on background thread)
        socketServer.start()

        logger.info("mcmonad-core fully initialized")

        // AppKit's event loop owns the lifetime of every registration.
        // In particular, Carbon callbacks and event taps borrow their owner.
        withExtendedLifetime((executor, eventBridge, dragHandler, mouseDownMonitor, terminationWatch)) {
            NSApplication.shared.run()
        }
    }
}
