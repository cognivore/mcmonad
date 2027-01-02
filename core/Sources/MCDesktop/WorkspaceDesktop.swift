import CoreGraphics
import Foundation
import MCAsk
import MCAwake
import MCIndex
import MCLauncher
import MCLinks
import MCLog
import MCMenu
import MCOverlay
import MCQuery
import MCTimer
import MCWindowModel
import MCWindowServer

/// Each desktop client sees the part of this session it consumes.
/// Only the composition root owns the unrestricted event sender.
@MainActor
private struct Session: LauncherServices, MenuServices {
    let services: WindowServices
    let query: QueryServer
    let index: ScreenIndex
    let summaries: WhatsUpCache
    let ledger: AskLedger
    let awake: AwakeController?

    var snapshot: OverlaySnapshot? { query.snapshot }
    func focus(_ id: UInt32, _ pid: Int32) { services.send(.menuFocusWindow(windowId: id, pid: pid)) }
    func view(_ tag: String) { services.send(.menuViewWorkspace(tag: tag)) }
    func displays() -> [(AttachedDisplay, ScreenRole)] { services.displays() }
    func setScreenRole(_ uuid: String, _ role: ScreenRole) { services.setRole(uuid, role) }
    func startTimer(_ seconds: TimeInterval, _ label: String) { services.send(.timerStart(seconds: seconds, label: label)) }

    var screenIndexStatus: String? { index.status }
    var monitoringMinutes: Int? { summaries.remainingMinutes }
    var recentAsks: ([Ask.Receipt], Ask.Retention)? { (ledger.recent(), ledger.retention) }
    func setMonitoring(_ enabled: Bool) { summaries.setEnabled(enabled) }
    func toggleDebug() { services.send(.menuToggleDebug) }
}

/// The optional desktop owns its services for the lifetime of the window server.
/// Selections go back through the brain so they follow the same workspace and
/// focus rules as a hotkey, including when the target is parked.
@MainActor
final class WorkspaceDesktop: Desktop {
    private let menu: StatusBarController
    private let timers: TimerController
    private let overlay: OverlayManager
    private let launcher: SpotlightController
    private let links: LinkRouter
    private let session: Session

    init(_ services: WindowServices) {
        let send = services.send
        overlay = OverlayManager(bounds: services.bounds, onEnable: services.probe)
        let links = LinkRouter(send: send)
        let query = QueryServer(
            enqueue: { event in Task { @MainActor in send(event) } },
            readFrame: AXWindowService.readFrame,
            openLink: { [weak links] link, pids in links?.receive(link, senderPids: pids) ?? false }
        )
        let ledger = AskLedger()
        let index = ScreenIndex { PermissionAudit.executableReplaced }
        let summaries = WhatsUpCache(
            text: { [index] in index.entry(for: $0)?.text },
            textHash: { [index] in index.entry(for: $0)?.textHash },
            quiet: { ScreenIndex.secondsSinceInput() >= ScreenIndex.idleAfter },
            ledger: ledger
        )
        let awake = AwakeController.inBundle().map { AwakeController(cli: $0) }
        if awake != nil { AwakeController.refreshGuard() }

        let session = Session(services: services, query: query, index: index,
                              summaries: summaries, ledger: ledger, awake: awake)
        let launcher = SpotlightController(desktop: session)
        menu = StatusBarController(desktop: session, searchWindows: launcher.showWindowSearch)
        timers = TimerController { send(.timer($0)) }
        self.links = links
        self.session = session
        self.launcher = launcher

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
        awake?.onPreview = { [weak launcher] in launcher?.awakeUpdated() }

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

    func execute(_ command: DesktopCommand) {
        switch command {
        case .setWorkspaceIndicator(let tag): menu.updateWorkspace(tag)
        case .setDebugOverlays(let enabled): overlay.setEnabled(enabled)
        case .showSpotlight(let mode): launcher.toggle(mode)
        case .setTimers(let list): timers.setTimers(list)
        case .setOcrIndex(let enabled): session.index.setEnabled(enabled)
        case .setLinkBrowsers(let bundleIds): links.setBrowsers(bundleIds)
        case .setOverlayState(let snapshot):
            session.query.update(snapshot)
            session.index.noteSnapshot(snapshot)
            session.summaries.noteSnapshot(snapshot)
            menu.refreshIcon()
            overlay.apply(snapshot)
        case .openLink(let id, let window, let quiet, let from, let workspace):
            links.open(id: id, target: window, quiet: quiet, from: from, workspace: workspace)
        case .workspaceReply(let id, let reply, let from, let workspace):
            if let placement = session.query.control.deliver(id, reply: reply, from: from, workspace: workspace) {
                links.showPlacement(sender: placement.sender, from: placement.from, to: placement.to)
            }
        case .ignoredAttributionReply(let frame, let ids):
            session.query.deliver(screenFrame: frame, windowIds: ids)
        }
    }

    func screensChanged() { menu.refreshIcon() }
    func noteFocus() { links.noteFocus() }
    func isFocusEcho(of pid: Int32) -> Bool { links.isEcho(of: pid) }
    func focusedWindow(_ windowId: UInt32) { launcher.noteFocus(windowId) }
}
