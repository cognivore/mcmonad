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

/// The menu and launcher see their own service protocols. Route their
/// selections through the brain so parked windows follow the same rules
/// as hotkeys.
@MainActor
struct WorkspaceDesktop: LauncherServices, MenuServices {
    private let services: WindowServices
    private let query: QueryServer
    let index: ScreenIndex
    let summaries: WhatsUpCache
    let ledger: AskLedger
    let awake: AwakeController?

    var snapshot: OverlaySnapshot? { query.snapshot }
    func focus(_ id: UInt32, _ pid: Int32) {
        if let target = WindowTarget(observed: (id, pid)) { services.send(.menuFocusWindow(target)) }
    }
    func view(_ tag: String) { services.send(.menuViewWorkspace(tag: tag)) }
    func displays() -> [(AttachedDisplay, ScreenRole)] { services.displays() }
    func setScreenRole(_ uuid: String, _ role: ScreenRole) { services.setRole(uuid, role) }
    func startTimer(_ seconds: TimeInterval, _ label: String) { services.send(.timerStart(seconds: seconds, label: label)) }

    var screenIndexStatus: String? { index.status }
    var monitoringMinutes: Int? { summaries.remainingMinutes }
    var recentAsks: ([Ask.Receipt], Ask.Retention)? { (ledger.recent(), ledger.retention) }
    func setMonitoring(_ enabled: Bool) { summaries.setEnabled(enabled) }
    func toggleDebug() { services.send(.menuToggleDebug) }

    /// Assemble the desktop for the lifetime of a window server run.
    static func install(_ services: WindowServices) -> Desktop {
        let send = services.send
        let overlay = OverlayManager(bounds: services.bounds, onEnable: services.probe)
        let links = LinkRouter(send: send)
        let query = QueryServer(
            enqueue: { event in Task { @MainActor in send(event) } },
            frameReader: { AXWindowService().readFrame },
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

        let session = Self(services: services, query: query, index: index,
                           summaries: summaries, ledger: ledger, awake: awake)
        let launcher = SpotlightController(desktop: session)
        let menu = StatusBarController(desktop: session, searchWindows: launcher.showWindowSearch)
        let timers = TimerController { send(.timer($0)) }

        index.onUpdated = { [weak launcher, weak summaries] in
            launcher?.refresh(.index)
            summaries?.noteTextChanged()
        }
        index.onPassEnded = { [weak launcher, weak summaries] forced in
            // A forced pass belongs to the foreground query that requested it.
            if !forced { summaries?.refreshNow() }
            launcher?.screenIndexPassEnded(forced: forced)
        }
        summaries.onUpdated = { [weak launcher] in launcher?.refresh(.summaries) }
        awake?.onPreview = { [weak launcher] in launcher?.refresh(.awake) }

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

        return Desktop(isFocusEcho: links.isEcho) { event in
            switch event {
            case .screensChanged: menu.refreshIcon()
            case .focusObserved: links.noteFocus()
            case .windowFocused(let id): launcher.noteFocus(id)
            case .command(.setWorkspaceIndicator(let tag)): menu.updateWorkspace(tag)
            case .command(.setDebugOverlays(let enabled)): overlay.setEnabled(enabled)
            case .command(.showSpotlight(let mode)): launcher.toggle(mode)
            case .command(.setTimers(let list)): timers.setTimers(list)
            case .command(.setOcrIndex(let enabled)): index.setEnabled(enabled)
            case .command(.setLinkBrowsers(let bundleIds)): links.setBrowsers(bundleIds)
            case .command(.setOverlayState(let snapshot)):
                query.update(snapshot)
                index.noteSnapshot(snapshot)
                summaries.noteSnapshot(snapshot)
                menu.refreshIcon()
                overlay.apply(snapshot)
            case .command(.openLink(let id, let window, let quiet, let from, let workspace)):
                links.open(id: id, target: window, quiet: quiet, from: from, workspace: workspace)
            case .command(.workspaceReply(let id, let reply, let from, let workspace)):
                if let placement = query.control.deliver(id, reply: reply, from: from, workspace: workspace) {
                    links.showPlacement(sender: placement.sender, from: placement.from, to: placement.to)
                }
            case .command(.ignoredAttributionReply(let frame, let ids)):
                query.deliver(screenFrame: frame, windowIds: ids)
            }
        }
    }
}
