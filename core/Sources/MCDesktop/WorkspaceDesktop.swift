import CoreGraphics
import MCAsk
import MCAwake
import MCIndex
import MCLater
import MCLauncher
import MCLinks
import MCLog
import MCMenu
import MCOverlay
import MCQuery
import MCTimer
import MCWindowModel
import MCWindowServer

/// The optional desktop owns its services for the lifetime of the window server.
/// Selections go back through the brain so they follow the same workspace and
/// focus rules as a hotkey, including when the target is parked.
@MainActor
final class WorkspaceDesktop: Desktop {
    private let menu = StatusBarController()
    private let timers = TimerController()
    private let overlay: OverlayManager
    private let launcher: SpotlightController
    private let links: LinkRouter
    private let query: QueryServer
    private let index: ScreenIndex
    private let summaries: WhatsUpCache

    init(_ services: WindowServices) {
        overlay = OverlayManager(bounds: services.bounds, onEnable: services.probe)
        links = LinkRouter(send: services.send)
        query = QueryServer(
            send: services.send,
            readFrame: AXWindowService.readFrame,
            openLink: { [weak links] link, pids in links?.receive(link, senderPids: pids) ?? false }
        )

        let ledger = AskLedger()
        launcher = SpotlightController(askLedger: ledger)
        index = ScreenIndex { PermissionAudit.executableReplaced }
        summaries = WhatsUpCache(
            text: { [index] in index.entry(for: $0)?.text },
            textHash: { [index] in index.entry(for: $0)?.textHash },
            quiet: { ScreenIndex.secondsSinceInput() >= ScreenIndex.idleAfter },
            ledger: ledger
        )
        menu.recentAsks = { (ledger.recent(), ledger.retention) }

        connectNavigation(services)
        connectSearch()
        connectTimers(services.send)
        connectAwake()
        menu.setup()
        query.start()

        for line in PermissionAudit.take() {
            logStderr("PERMS: \(line.label)=\(line.value)\n")
        }
        // Speech authorization must run after AppKit's event loop starts.
        Task { @MainActor [weak launcher] in
            try? await Task.sleep(for: .seconds(2))
            launcher?.primeVoiceAuthorization()
        }
    }

    private func connectNavigation(_ services: WindowServices) {
        let send = services.send
        let snapshot = { [query] in query.snapshot }
        let focus = { (windowId: UInt32, pid: Int32) in send(.menuFocusWindow(windowId: windowId, pid: pid)) }
        let view = { (tag: String) in send(.menuViewWorkspace(tag: tag)) }

        menu.snapshotProvider = snapshot
        menu.onFocusWindow = focus
        menu.onViewWorkspace = view
        menu.onToggleDebugOverlays = { send(.menuToggleDebug) }
        menu.onSearchWindows = { [weak launcher] in launcher?.showWindowSearch() }

        launcher.snapshotProvider = snapshot
        launcher.onFocusWindow = focus
        launcher.onViewWorkspace = view
        launcher.displays = services.displays
        launcher.onSetScreenRole = services.setRole

        let later = LaterController()
        later.snapshotProvider = snapshot
        later.onFocusWindow = focus
        later.onViewWorkspace = view
        later.onOpenLauncher = { [weak launcher] in launcher?.showLater(at: $0) }
        later.onOpenLauncherWithText = { [weak launcher] in launcher?.showCommand($0) }
        later.onChanged = { [weak launcher] in launcher?.laterUpdated() }
        launcher.later = later
    }

    private func connectSearch() {
        launcher.screenIndex = index
        launcher.whatsUpCache = summaries
        menu.screenIndexStatus = { [index] in index.status }
        menu.monitoringMinutes = { [summaries] in summaries.remainingMinutes }
        menu.onSetWhatsUpMonitoring = { [summaries] in summaries.setEnabled($0) }

        index.onUpdated = { [weak launcher, weak summaries] in
            launcher?.screenIndexUpdated()
            summaries?.noteTextChanged()
        }
        index.onPassEnded = { [weak launcher, weak summaries] forced in
            // A forced pass belongs to the foreground query that requested it.
            if !forced { summaries?.refreshNow() }
            launcher?.screenIndexPassEnded(forced: forced)
        }
        summaries.onUpdated = { [weak launcher] in launcher?.whatsUpUpdated() }
    }

    private func connectTimers(_ send: @escaping @MainActor (IPCEvent) -> Void) {
        launcher.onStartTimer = { send(.timerStart(seconds: $0, label: $1)) }
        timers.onFired = { send(.timerFired(id: $0)) }
        timers.onCancel = { send(.timerCancel(id: $0)) }
        timers.onCancelAll = { send(.timerCancelAll) }
        timers.onSnooze = { send(.timerSnooze(seconds: $0, label: $1, workspace: $2)) }
        timers.onJump = { send(.timerJump(label: $0, workspace: $1)) }
        timers.onDismiss = { send(.timerDismiss(label: $0, workspace: $1)) }
    }

    private func connectAwake() {
        guard let path = AwakeController.inBundle() else { return }
        let awake = AwakeController(cli: path)
        AwakeController.refreshGuard()
        menu.awake = awake
        launcher.awake = awake
        awake.onPreview = { [weak launcher] in launcher?.awakeUpdated() }
    }

    func execute(_ command: DesktopCommand) {
        switch command {
        case .setWorkspaceIndicator(let tag): menu.updateWorkspace(tag)
        case .setDebugOverlays(let enabled): overlay.setEnabled(enabled)
        case .showSpotlight(let mode): launcher.toggle(mode)
        case .setTimers(let list): timers.setTimers(list)
        case .setOcrIndex(let enabled): index.setEnabled(enabled)
        case .setLinkBrowsers(let bundleIds): links.setBrowsers(bundleIds)
        case .setOverlayState(let snapshot):
            query.update(snapshot)
            index.noteSnapshot(snapshot)
            summaries.noteSnapshot(snapshot)
            menu.refreshIcon()
            overlay.apply(snapshot)
        case .openLink(let id, let window, let quiet, let from, let workspace):
            links.open(id: id, target: window, quiet: quiet, from: from, workspace: workspace)
        case .workspaceReply(let id, let reply, let from, let workspace):
            if let placement = query.control.deliver(id, reply: reply, from: from, workspace: workspace) {
                links.showPlacement(sender: placement.sender, from: placement.from, to: placement.to)
            }
        case .ignoredAttributionReply(let frame, let ids):
            query.deliver(screenFrame: frame, windowIds: ids)
        }
    }

    func screensChanged() { menu.refreshIcon() }
    func noteFocus() { links.noteFocus() }
    func isFocusEcho(of pid: Int32) -> Bool { links.isEcho(of: pid) }
    func focusedWindow(_ windowId: UInt32) { launcher.noteFocus(windowId) }
}
