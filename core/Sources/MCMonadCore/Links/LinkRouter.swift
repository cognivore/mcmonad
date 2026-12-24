import AppKit
@preconcurrency import ApplicationServices
import CoreServices
import Foundation
import MCLinkWire

/// Passes links to the browser window the brain picks.
///
/// A browser opens a link from outside in the window it had active last, and
/// takes no instruction about which. So the window is made that one first: for
/// a link the user is following, by focusing it; for a worker's link, by
/// borrowing the focus for a moment and giving it straight back.
///
/// The link is held here only. It is never logged and never sent to the brain.
@MainActor
final class LinkRouter {
    /// How long the brain may take to pick before the link goes on without it.
    private static let brainDeadline: UInt64 = 1_500_000_000
    private static let poll: UInt64 = 10_000_000
    private static let focusPolls = 60
    /// Left to the browser to notice its new window, and to act on the link.
    private static let borrowSettle: UInt64 = 120_000_000
    /// Echoes of a quiet delivery arrive this long after it.
    private static let echoSeconds: TimeInterval = 2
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
    private var borrowing = false
    private var settlingUntil = Date.distantPast
    /// The browser window last seen with the keyboard; nil until one is.
    private var lastUsed: (windowId: UInt32, pid: pid_t)?
    /// The same for each browser by itself: where a link given to it goes.
    private var lastUsedOf: [pid_t: UInt32] = [:]
    /// The browser a quiet link was last given to, whose echoes to drop.
    private var lent: pid_t?

    init(send: @escaping (IPCEvent) -> Void) { self.send = send }

    func showPlacement(_ text: String) { notice.show(text) }

    // MARK: - Setting up

    func setBrowsers(_ ids: [String]) {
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
    func receive(_ link: WebLink, senderPids: [Int32]) -> Bool {
        guard !browsers.isEmpty else { return false }
        lastId += 1
        let id = lastId
        waiting[id] = link
        noteFocus()
        let used = lastUsed.flatMap { browser(of: $0.pid) != nil ? $0 : nil }
        // A native fullscreen Space cannot be looked away from unnoticed.
        let retarget = !SkyLight.shared.shownSpaces().contains(where: \.isFullscreen)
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
    func open(id: Int, target: (windowId: UInt32, pid: pid_t)?, quiet: Bool, from: String?, workspace: String?) {
        guard let link = waiting.removeValue(forKey: id) else { return }
        // Without a window: the browser used last, else the preferred one.
        guard let browser = (target ?? lastUsed).flatMap({ browser(of: $0.pid) }) ?? browsers.first else {
            return logStderr("LINK: id=\(id) no browser left to open it\n")
        }
        let before = line
        line = Task { @MainActor in
            await before?.value
            if quiet { lent = target?.pid ?? pid(of: browser) }
            let deliver = { await self.deliver(link, id: id, to: browser, activates: !quiet) }
            let (picked, delivered) = quiet
                ? await borrow(target, while: deliver) : (await show(target), await deliver())
            logStderr("LINK: id=\(id) browser=\(browser.id) quiet=\(quiet) target=\(target.map { String($0.windowId) } ?? "-") picked=\(picked)\n")
            guard delivered else { return notice.show("\(browser.name) could not open a link") }
            if quiet {
                settlingUntil = Date().addingTimeInterval(Self.echoSeconds)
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

    private func show(_ target: (windowId: UInt32, pid: pid_t)?) async -> Bool {
        guard let target else { return false }
        if await inFront(target, polls: Self.focusPolls / 4) { return true }
        WindowFocus.focusWindow(pid: target.pid, windowId: target.windowId)
        guard await inFront(target, polls: Self.focusPolls) else { return false }
        try? await Task.sleep(nanoseconds: Self.borrowSettle)
        return true
    }

    /// Focus the window, hand the link over, and give the focus back. The
    /// link goes while the window has the focus: the browser looks for its
    /// active window when it handles the link, not when it was sent.
    private func borrow(
        _ target: (windowId: UInt32, pid: pid_t)?, while deliver: () async -> Bool
    ) async -> (picked: Bool, delivered: Bool) {
        defer { settlingUntil = Date().addingTimeInterval(Self.echoSeconds) }
        settlingUntil = Date().addingTimeInterval(Self.echoSeconds)
        guard let target else { return (false, await deliver()) }
        if lastUsedOf[target.pid] == target.windowId { return (true, await deliver()) }
        for _ in 0..<Self.launcherPolls where launcherIsOpen() {
            try? await Task.sleep(nanoseconds: 10 * Self.poll)
        }
        if launcherIsOpen() { return (false, await deliver()) }
        for _ in 0..<Self.typingPolls where Self.secondsSinceKey() < Self.typingPause {
            try? await Task.sleep(nanoseconds: 10 * Self.poll)
        }
        let front = NSWorkspace.shared.frontmostApplication
        let window = WindowFocus.frontmostFocusedWindow()
        borrowing = true
        defer { borrowing = false }
        WindowFocus.focusWindow(pid: target.pid, windowId: target.windowId)
        let picked = await inFront(target, polls: Self.focusPolls)
        if picked { try? await Task.sleep(nanoseconds: Self.borrowSettle) }
        let delivered = await deliver()
        if picked { try? await Task.sleep(nanoseconds: Self.borrowSettle) }
        settlingUntil = Date().addingTimeInterval(Self.echoSeconds)
        if let window {
            WindowFocus.focusWindow(pid: window.pid, windowId: window.windowId)
        } else {
            front?.activate()
        }
        for _ in 0..<Self.focusPolls
        where NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid && window?.pid != target.pid {
            try? await Task.sleep(nanoseconds: Self.poll)
        }
        return (picked, delivered)
    }

    /// Wait until the window is both the focused and the main window of the
    /// application in front. Browsers go by the main one, which can lag.
    private func inFront(_ target: (windowId: UInt32, pid: pid_t), polls: Int) async -> Bool {
        for _ in 0..<polls {
            if let now = WindowFocus.frontmostFocusedWindow(), now == target,
               makeMain(target) {
                remember(now)
                return true
            }
            try? await Task.sleep(nanoseconds: Self.poll)
        }
        return false
    }

    /// Whether the window is its application's main one; asks for it if not.
    private func makeMain(_ target: (windowId: UInt32, pid: pid_t)) -> Bool {
        func window(_ attribute: String) -> (AXUIElement, UInt32)? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(target.pid),
                                                attribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let element = unsafeDowncast(value as AnyObject, to: AXUIElement.self)
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(element, &id) == .success else { return nil }
            return (element, UInt32(id))
        }
        if window(kAXMainWindowAttribute)?.1 == target.windowId { return true }
        if let (element, id) = window(kAXFocusedWindowAttribute), id == target.windowId {
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        return false
    }

    private func launcherIsOpen() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
    }

    private static func secondsSinceKey() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }

    private func pid(of browser: Browser) -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: browser.id).first?.processIdentifier
    }

    private func browser(of pid: pid_t) -> Browser? {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        return browsers.first { $0.id == id }
    }

    private func remember(_ window: (windowId: UInt32, pid: pid_t)) {
        lastUsed = window
        lastUsedOf[window.pid] = window.windowId
    }

    /// Remember the browser window that has the keyboard, if one does. Called
    /// on every focus report. Accessibility's "main window" is no substitute:
    /// it can name a window the browser would not open a link in.
    func noteFocus() {
        guard !browsers.isEmpty, let now = WindowFocus.frontmostFocusedWindow(), browser(of: now.pid) != nil
        else { return }
        remember(now)
    }

    /// Whether to keep a focus report from the brain (see `isDeliveryEcho`).
    func isEcho(of pid: pid_t) -> Bool {
        guard borrowing || Date() < settlingUntil else { return false }
        return isDeliveryEcho(reported: pid, browser: lent, borrowing: borrowing, settling: true,
                              frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }
}
