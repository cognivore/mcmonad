import MCWindowModel
import MCWindowServer
import MCNotice
import MCLog
import AppKit
import CoreServices
import Foundation
import MCLinkWire

/// Suppress echoes while a browser has borrowed the focus. For two
/// seconds on either side, ignore only its background notifications.
struct DeliveryEcho {
    let browser: pid_t
    var expiry: ContinuousClock.Instant?

    func matches(_ pid: pid_t, at now: ContinuousClock.Instant = .now,
                 frontmost: () -> pid_t?) -> Bool {
        guard browser == pid else { return false }
        guard let expiry else { return true }
        return now < expiry && frontmost() != browser
    }
}

/// Passes links to the browser window the brain picks.
///
/// A browser opens a link from outside in the window it had active last, and
/// takes no instruction about which. So the window is made that one first: for
/// a link the user is following, by focusing it; for a worker's link, by
/// borrowing the focus for a moment and giving it straight back.
///
/// The link is held here only. It is never logged and never sent to the brain.
@MainActor
package final class LinkRouter {
    /// How long the brain may take to pick before the link goes on without it.
    private static let brainDeadline: UInt64 = 1_500_000_000
    private static let poll: UInt64 = 10_000_000
    private static let focusPolls = 60
    /// Left to the browser to notice its new window, and to act on the link.
    private static let borrowSettle: UInt64 = 120_000_000
    /// Ignore echoes for two seconds after a quiet delivery.
    private static var echoDeadline: ContinuousClock.Instant { .now + .seconds(2) }
    /// A borrowed focus takes keystrokes with it: wait for a pause in typing.
    private static let typingPause: TimeInterval = 0.7
    private static let typingPolls = 100
    /// Our own launcher closes when it loses the focus: wait for it, half a
    /// minute at most.
    private static let launcherPolls = 300
    private static let askedDefaultKey = "linkBrowserAskedDefault"

    private struct Browser { let id: String; let app: URL; let name: String }

    private let notice = LinkNotice()
    private let send: (IPCEvent) -> Void
    /// In the order of the config.
    private var browsers: [Browser] = []
    private var waiting: [Int: WebLink] = [:]
    private var lastId = 0
    private var line: Task<Void, Never>?
    /// The browser window last seen with the keyboard; nil until one is.
    private var lastUsed: WindowTarget?
    /// The same for each browser by itself: where a link given to it goes.
    private var lastUsedOf: [pid_t: UInt32] = [:]
    private var echo: DeliveryEcho?

    package init(send: @escaping (IPCEvent) -> Void) { self.send = send }

    package func showPlacement(sender: String, from: String?, to: String) {
        notice.show(placementText(sender: sender, from: from, to: to))
    }

    // MARK: - Setting up

    package func setBrowsers(_ ids: [String]) {
        browsers = ids.compactMap { id in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                logStderr("LINK: \(id) is not installed; no links go there\n")
                return nil
            }
            return Browser(id: id, app: app, name: app.deletingPathExtension().lastPathComponent)
        }
        // With none the file stays: a helper that is still the default
        // browser keeps opening links in the browser it names.
        guard let first = browsers.first else { return }
        do {
            try Data((first.id + "\n").utf8).write(to: LinkPaths.browser, options: .atomic)
        } catch {
            logStderr("LINK: cannot write \(LinkPaths.browser.path): \(error.localizedDescription)\n")
        }
        startHelper()
    }

    /// Register the helper, keep it running, and ask once for it to be the
    /// default browser. macOS puts the question to the user.
    private func startHelper() {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MCMonadLinks.app")
        guard let id = Bundle(url: helper)?.bundleIdentifier else {
            logStderr("LINK: no helper at \(helper.path); links are not routed\n")
            return
        }
        let registered = LSRegisterURL(helper as CFURL, true)
        if registered != noErr { logStderr("LINK: registering the helper failed: \(registered)\n") }
        // One left from before a deploy is running the old program.
        for old in NSRunningApplication.runningApplications(withBundleIdentifier: id) { old.terminate() }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: helper, configuration: configuration)
            } catch {
                logStderr("LINK: the helper did not start: \(error.localizedDescription)\n")
                return
            }
            await becomeDefault(helper, id: id)
        }
    }

    private func becomeDefault(_ helper: URL, id: String) async {
        func isDefault() -> Bool {
            ["http://localhost", "https://localhost"].allSatisfy {
                NSWorkspace.shared.urlForApplication(toOpen: URL(string: $0)!)
                    .flatMap { Bundle(url: $0)?.bundleIdentifier } == id
            }
        }
        guard !isDefault() else { return logStderr("LINK: default browser: yes\n") }
        guard !UserDefaults.standard.bool(forKey: Self.askedDefaultKey) else {
            return logStderr("LINK: default browser: no (asked before)\n")
        }
        UserDefaults.standard.set(true, forKey: Self.askedDefaultKey)
        for scheme in ["http", "https"] where !isDefault() {
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: helper, toOpenURLsWithScheme: scheme)
            } catch {
                logStderr("LINK: default for \(scheme): \(error.localizedDescription)\n")
            }
        }
        logStderr("LINK: default browser: \(isDefault() ? "yes" : "no")\n")
    }

    // MARK: - A link arrives

    /// Take a link. False when links are not routed, and the caller keeps it.
    package func receive(_ link: WebLink, senderPids: [Int32]) -> Bool {
        guard !browsers.isEmpty else { return false }
        lastId += 1
        let id = lastId
        waiting[id] = link
        noteFocus()
        let used = lastUsed.flatMap { browser(of: $0.pid) != nil ? $0 : nil }
        // A native fullscreen Space cannot be looked away from unnoticed.
        let retarget = !WindowFocus.showsFullscreen
        logStderr("LINK: id=\(id) senders=\(senderPids) used=\(used.map { String($0.windowId) } ?? "-") retarget=\(retarget)\n")
        send(.linkOpened(id: id, senderPids: senderPids, lastUsed: used, retarget: retarget))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.brainDeadline)
            guard waiting[id] != nil else { return }
            logStderr("LINK: id=\(id) no answer from the brain\n")
            open(id: id, target: nil, quiet: false, from: nil, workspace: nil)
        }
        return true
    }

    /// The brain's answer. Links are handed over one at a time, in order.
    package func open(id: Int, target: WindowTarget?, quiet: Bool, from: String?, workspace: String?) {
        guard let link = waiting.removeValue(forKey: id) else { return }
        // Without a window: the browser used last, else the preferred one.
        guard let browser = (target ?? lastUsed).flatMap({ browser(of: $0.pid) }) ?? browsers.first else {
            return logStderr("LINK: id=\(id) no browser left to open it\n")
        }
        let before = line
        line = Task { @MainActor in
            await before?.value
            let deliver = { await self.deliver(link, id: id, to: browser, activates: !quiet) }
            let (picked, delivered) = quiet
                ? await borrow(target, from: browser, while: deliver)
                : (await focusForDelivery(target, quiet: false), await deliver())
            logStderr("LINK: id=\(id) browser=\(browser.id) quiet=\(quiet) target=\(target.map { String($0.windowId) } ?? "-") picked=\(picked)\n")
            guard delivered else { return notice.show("\(browser.name) could not open a link") }
            if quiet {
                echo?.expiry = Self.echoDeadline
                notice.show(linkNoticeText(site: link.url.host ?? browser.name, from: from, to: picked ? workspace : nil, browser: browser.name))
            }
        }
    }

    private func deliver(_ link: WebLink, id: Int, to browser: Browser, activates: Bool) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        do {
            _ = try await NSWorkspace.shared.open([link.url], withApplicationAt: browser.app,
                                                  configuration: configuration)
            return true
        } catch {
            logStderr("LINK: id=\(id) the browser did not take it: \((error as NSError).code)\n")
            return false
        }
    }

    // MARK: - Making a window the last active one

    /// A foreground link gives the brain's focus request a head start.
    /// When we request focus ourselves, let the browser settle once both
    /// its focused window and main window agree with the chosen target.
    func focusForDelivery(
        _ target: WindowTarget?, quiet: Bool,
        focus: @MainActor (WindowTarget) -> Void = WindowFocus.focus,
        front: @MainActor () -> WindowTarget? = WindowFocus.frontmostFocusedWindow,
        makeMain: @MainActor (WindowTarget) -> Bool = WindowFocus.makeMain,
        wait: @MainActor (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> Bool {
        guard let target else { return false }
        let gracePolls = quiet ? 0 : Self.focusPolls / 4
        for poll in 0..<(gracePolls + Self.focusPolls) {
            if poll == gracePolls { focus(target) }
            if front() == target, makeMain(target) {
                remember(target)
                if poll >= gracePolls { await wait(Self.borrowSettle) }
                return true
            }
            await wait(Self.poll)
        }
        return false
    }

    // A where-clause on a for loop would keep querying AppKit after it
    // stopped blocking the handoff. Sample only until the first clear poll.
    static func wait(_ limit: Int, every interval: UInt64, while busy: () -> Bool) async {
        for _ in 0..<limit {
            guard busy() else { return }
            try? await Task.sleep(nanoseconds: interval)
        }
    }

    /// Focus the window, hand the link over, and give the focus back. The
    /// link goes while the window has the focus: the browser looks for its
    /// active window when it handles the link, not when it was sent.
    private func borrow(
        _ target: WindowTarget?, from browser: Browser, while deliver: () async -> Bool
    ) async -> (picked: Bool, delivered: Bool) {
        let pid = target?.pid ?? NSRunningApplication.runningApplications(withBundleIdentifier: browser.id)
            .first?.processIdentifier
        echo = pid.map { DeliveryEcho(browser: $0, expiry: Self.echoDeadline) }
        defer { echo?.expiry = Self.echoDeadline }
        guard let target else { return (false, await deliver()) }
        if lastUsedOf[target.pid] == target.windowId { return (true, await deliver()) }
        func launcherIsOpen() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }
        await Self.wait(Self.launcherPolls, every: 10 * Self.poll, while: launcherIsOpen)
        if launcherIsOpen() { return (false, await deliver()) }
        await Self.wait(Self.typingPolls, every: 10 * Self.poll) {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < Self.typingPause
        }
        let front = NSWorkspace.shared.frontmostApplication
        let window = WindowFocus.frontmostFocusedWindow()
        echo = DeliveryEcho(browser: target.pid, expiry: nil)
        let picked = await focusForDelivery(target, quiet: true)
        let delivered = await deliver()
        if picked { try? await Task.sleep(nanoseconds: Self.borrowSettle) }
        if let window {
            WindowFocus.focus(window)
        } else {
            front?.activate()
        }
        await Self.wait(Self.focusPolls, every: Self.poll) {
            window?.pid != target.pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
        }
        return (picked, delivered)
    }

    private func browser(of pid: pid_t) -> Browser? {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        return browsers.first { $0.id == id }
    }

    private func remember(_ window: WindowTarget) {
        lastUsed = window
        lastUsedOf[window.pid] = window.windowId
    }

    /// Remember the browser window that has the keyboard, if one does. Called
    /// on every focus report. Accessibility's "main window" is no substitute:
    /// it can name a window the browser would not open a link in.
    package func noteFocus() {
        guard !browsers.isEmpty, let now = WindowFocus.frontmostFocusedWindow(), browser(of: now.pid) != nil
        else { return }
        remember(now)
    }

    package func isEcho(of pid: pid_t) -> Bool {
        echo?.matches(pid) { NSWorkspace.shared.frontmostApplication?.processIdentifier } ?? false
    }
}
