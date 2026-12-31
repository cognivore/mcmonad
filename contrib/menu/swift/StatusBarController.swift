import MCWindowModel
import MCAsk
import MCAwake
import AppKit

// AI-assisted update (the "Questions to Claude" submenu, addAsks; Codex
// first, Claude as fallback): model claude-opus-5-5; reasoning effort
// unavailable (not exposed by the harness).
// AI-assisted update (Keep awake: addAwake, its actions, and "Open Login
// Items…" under Permissions): model claude-opus-5-5; reasoning effort
// unavailable (not exposed by the harness).

/// The mcmonad-core menubar item.
///
/// Displays:
///   - One small tag per connected screen, ordered left-to-right by
///     physical position, showing that screen's current workspace —
///     inspired by AeroSpace's menu bar icon. The active screen's tag
///     is rendered as a filled pill; the others are plain text. Redrawn
///     on every overlay snapshot and every screen-count change, so it
///     always matches however many displays are attached right now.
///   - A dropdown menu rebuilt on every open from the cached overlay
///     snapshot pushed from Haskell, showing each visible workspace
///     with its windows indented underneath, then hidden workspaces,
///     then a debug-overlays toggle at the bottom.
@MainActor
package final class StatusBarController: NSObject, NSMenuDelegate {
    package override init() { super.init() }

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    /// Snapshot read at menu-open time, supplied by the OverlayManager.
    /// `() -> OverlaySnapshot?` so we always get the freshest value.
    package var snapshotProvider: (() -> OverlaySnapshot?)?
    /// The screen index's one-line status, read fresh on every open.
    package var screenIndexStatus: (() -> String)?
    /// The receipts of recent questions to the models, newest first, and the
    /// policy they are kept under.
    package var recentAsks: (() -> ([Ask.Receipt], Ask.Retention))?
    package var monitoringMinutes: (() -> Int?)?
    package var onSetWhatsUpMonitoring: ((Bool) -> Void)?
    /// Keep awake; nil when this MCMonadCore.app has no `awake`.
    package var awake: AwakeController?

    /// Fires when the user clicks the "Debug frame overlays" item.
    /// The main module wires this to send `menuToggleDebug` to Haskell.
    package var onToggleDebugOverlays: (() -> Void)?

    /// Fires when the user clicks a window entry inside a workspace
    /// submenu. The main module wires this to send `menuFocusWindow`.
    package var onFocusWindow: ((UInt32, Int32) -> Void)?

    /// Fires when the user clicks a workspace row. The main module
    /// wires this to send `menuViewWorkspace`.
    package var onViewWorkspace: ((String) -> Void)?

    /// Fires when the user clicks "Search windows…". The main module
    /// wires this to open the fuzzy window-search dropdown.
    package var onSearchWindows: (() -> Void)?

    package func setup() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        self.statusItem = item
        refreshIcon()
    }

    /// Redraws the per-screen tag icon from the latest cached snapshot.
    /// Call after every overlay-snapshot push and every screen-count
    /// change (see StatusBarController wiring in Main.swift).
    package func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let screens = snapshotProvider?()?.screens ?? []
        guard !screens.isEmpty else {
            button.image = Self.fallbackIcon()
            button.title = modeMarker ?? ""
            return
        }
        button.image = Self.makeScreenTagsIcon(screens: screens, modeMarker: modeMarker)
        button.title = ""
    }

    /// The old static icon, used only before Haskell's first snapshot
    /// arrives (no per-screen data to draw yet).
    private static func fallbackIcon() -> NSImage {
        let bundle = Bundle.main
        if let iconPath = bundle.path(forResource: "MenuBarIcon", ofType: "png"),
           let icon = NSImage(contentsOfFile: iconPath) {
            icon.isTemplate = true
            icon.size = NSSize(width: 18, height: 18)
            return icon
        }
        let execDir = ProcessInfo.processInfo.arguments[0]
        let resourceDir = (execDir as NSString)
            .deletingLastPathComponent + "/../Resources"
        if let icon = NSImage(contentsOfFile: resourceDir + "/MenuBarIcon.png") {
            icon.isTemplate = true
            icon.size = NSSize(width: 18, height: 18)
            return icon
        }
        // Nothing to load — a blank 1x1 template so the status item still
        // occupies a slot (its title carries "MC" as a last resort).
        let blank = NSImage(size: NSSize(width: 1, height: 1))
        blank.isTemplate = true
        return blank
    }

    /// One pill/tag per screen, left-to-right by physical position
    /// (`frame.origin.x`), sized to the menu bar's ~18-22pt height and
    /// widened dynamically to fit however many screens are attached.
    ///
    /// Template images are alpha-only masks — AppKit tints them per the
    /// current light/dark menu bar, ignoring any RGB we draw. So the
    /// active screen's highlight can't be a color: instead its pill is
    /// filled opaque and its tag text is cut out of that fill with
    /// `.destinationOut` (erasing alpha where the glyphs are), which
    /// reads as light-text-on-a-solid-pill once tinted either way.
    /// Inactive screens are just plain opaque text, no pill.
    private static func makeScreenTagsIcon(screens: [OverlayScreenEntry], modeMarker: String?) -> NSImage {
        let height: CGFloat = 18
        let vPad: CGFloat = 1.5
        let hPad: CGFloat = 4
        let gap: CGFloat = 4
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.black
        ]

        let ordered = screens.sorted { $0.frame.origin.x < $1.frame.origin.x }
        var tags: [(text: NSAttributedString, size: NSSize, isActive: Bool)] = ordered.map { s in
            let str = NSAttributedString(string: s.workspaceTag, attributes: textAttrs)
            return (str, str.size(), s.isActive)
        }
        if let modeMarker {
            let str = NSAttributedString(string: modeMarker, attributes: textAttrs)
            tags.append((str, str.size(), false))
        }
        let pillWidths = tags.map { $0.size.width + hPad * 2 }
        let totalWidth = pillWidths.reduce(0, +) + gap * CGFloat(max(0, tags.count - 1))
        let size = NSSize(width: max(totalWidth, 1), height: height)

        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            var x: CGFloat = 0
            for (tag, width) in zip(tags, pillWidths) {
                let pillRect = NSRect(x: x, y: vPad, width: width, height: height - vPad * 2)
                let textOrigin = NSPoint(
                    x: pillRect.midX - tag.size.width / 2,
                    y: pillRect.midY - tag.size.height / 2
                )
                if tag.isActive {
                    NSBezierPath(roundedRect: pillRect, xRadius: 3, yRadius: 3).fill()
                    ctx.saveGState()
                    ctx.setBlendMode(.destinationOut)
                    tag.text.draw(at: textOrigin)
                    ctx.restoreGState()
                } else {
                    tag.text.draw(at: textOrigin)
                }
                x += width + gap
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The marker the brain appends to its workspace indicator while a
    /// non-default input mode (resize mode and the like) is active, drawn
    /// after the per-screen tags. Nil in the default mode.
    private var modeMarker: String?

    /// Haskell's `SetWorkspaceIndicator`: the current workspace's tag,
    /// followed by a space and a marker while a non-default input mode is
    /// active. The tags themselves are drawn per screen from the overlay
    /// snapshot, so only the marker is taken from here; without it there
    /// is no sign anywhere that keys are in another mode.
    package func updateWorkspace(_ indicator: String) {
        let marker = indicator.split(separator: " ").count > 1 && indicator.hasSuffix(Self.modeMarkerSymbol)
            ? Self.modeMarkerSymbol : nil
        guard marker != modeMarker else { return }
        modeMarker = marker
        refreshIcon()
    }

    /// U+2020 DAGGER, as sent by `MCMonad.Operations.windows`.
    private static let modeMarkerSymbol = "\u{2020}"

    // MARK: - NSMenuDelegate

    package func menuWillOpen(_ menu: NSMenu) {
        rebuild(menu: menu, audit: PermissionAudit.take)
    }

    // MARK: - Menu construction

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    func rebuild(menu: NSMenu, audit: () -> [PermissionAudit.Line]) {
        menu.removeAllItems()
        let snapshot = snapshotProvider?()

        menu.addNote("mcmonad")
        let minutes = monitoringMinutes?()
        let title = minutes.map { "Turn off What's up · \($0) min left" } ?? "Turn on What's up for 1 hour…"
        let monitoring = action(title, #selector(toggleWhatsUpMonitoring(_:)))
        monitoring.state = minutes == nil ? .off : .on
        menu.addItem(monitoring)
        if let status = screenIndexStatus?() {
            menu.addNote("Screen index: \(status)")
        }
        if let (receipts, retention) = recentAsks?() {
            addAsks(receipts, retention: retention, to: menu)
        }
        if let awake { addAwake(awake, to: menu) }
        menu.addItem(.separator())
        menu.addItem(action("Search windows…", #selector(searchWindowsClicked(_:))))
        menu.addItem(.separator())

        if let snapshot {
            menu.addNote("DISPLAYED")
            for screen in snapshot.screens {
                addWorkspace(.displayed(screen), to: menu)
            }
            if !snapshot.hiddenWorkspaces.isEmpty {
                menu.addItem(.separator())
                menu.addNote("HIDDEN")
                for workspace in snapshot.hiddenWorkspaces {
                    addWorkspace(.hidden(workspace), to: menu)
                }
            }
            menu.addItem(.separator())
            addPermissions(audit(), to: menu)
        } else {
            menu.addNote("Waiting for state…")
            menu.addItem(.separator())
        }

        let debug = action("Debug frame overlays", #selector(toggleDebugClicked(_:)))
        debug.state = snapshot?.debugOverlays == true ? .on : .off
        menu.addItem(debug)
        menu.addItem(.separator())
        // Quit follows the application responder chain.
        menu.addItem(withTitle: "Quit mcmonad-core", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// "Questions to models", with a row per receipt kept: when, which
    /// feature, how it ended, how long, tokens, how many windows or
    /// workspaces the answer named, and which CLIs it went to. Never what
    /// was asked.
    private func addAsks(_ receipts: [Ask.Receipt], retention: Ask.Retention, to menu: NSMenu) {
        let tokens = receipts.reduce(0) { $0 + $1.tokens }
        let title = receipts.isEmpty
            ? "Questions to models: none in \(retention.hours) h"
            : "Questions to models: \(receipts.count) in \(retention.hours) h · \(tokens) tokens"
        let sub = NSMenu()
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        for receipt in receipts.prefix(40) {
            sub.addNote(receipt.menuLine(clock: clock.string(from:)))
        }
        if receipts.count > 40 {
            sub.addNote("… \(receipts.count - 40) earlier")
        }
        sub.addItem(.separator())
        sub.addNote(retention.receipts == .log
            ? "Kept in memory and in mcmonad-core.log (ASK: lines)"
            : "Kept in memory only")
        menu.addSubmenu(sub, titled: title)
    }

    /// "Keep awake": the running session's line and Stop, or the lengths
    /// to start one with. Everything shown is awake's own words.
    private func addAwake(_ awake: AwakeController, to menu: NSMenu) {
        let sub = NSMenu()
        let title: String
        if awake.isRunning {
            let report = awake.report
            title = "Keep awake: \(report?.line ?? "starting…")\(report?.warning == nil ? "" : " ⚠")"
            if let warning = report?.warning { sub.addNote("⚠ \(warning)") }
            if let holders = report?.holders, !holders.isEmpty {
                sub.addNote("Also keeping the Mac awake:")
                for h in holders { sub.addNote("   \(h.process) (pid \(h.pid)): \(h.what)") }
            }
            sub.addItem(.separator())
            sub.addItem(action("Stop (normal sleep comes back)", #selector(stopAwakeClicked(_:))))
        } else {
            title = "Keep awake"
            sub.addNote("Locked and dark with the lid closed; then the Mac sleeps")
            sub.addNote("Or type “awake 2h” in the launcher")
            for choice in AwakeController.choices {
                let item = action(choice.title, #selector(startAwakeClicked(_:)))
                item.representedObject = choice.length
                sub.addItem(item)
            }
            if let outcome = awake.outcome {
                sub.addItem(.separator())
                sub.addNote("Last: \(outcome)")
            }
        }
        // The standing macOS last gave; asking again happens off the main thread.
        AwakeController.refreshGuard()
        if AwakeController.guardStatus != .enabled {
            sub.addItem(.separator())
            sub.addNote("⚠ Guard \(AwakeController.guardLine)")
            sub.addItem(action("Open Login Items…", #selector(openLoginItemsClicked(_:))))
        }
        menu.addSubmenu(sub, titled: title)
    }

    private func addPermissions(_ lines: [PermissionAudit.Line], to menu: NSMenu) {
        let missing = lines.contains { $0.ok == false }
        let submenu = NSMenu()
        for line in lines {
            let mark: String
            switch line.ok {
            case .some(true): mark = "✓ "
            case .some(false): mark = "✗ "
            case .none: mark = "   "
            }
            submenu.addNote("\(mark)\(line.label): \(line.value)")
        }
        submenu.addItem(.separator())
        submenu.addItem(action("Open Privacy & Security…", #selector(openPrivacyClicked(_:))))
        if awake != nil {
            submenu.addItem(action("Open Login Items…", #selector(openLoginItemsClicked(_:))))
        }
        submenu.addItem(action("Copy audit", #selector(copyAuditClicked(_:))))
        menu.addSubmenu(submenu, titled: missing ? "Permissions ⚠" : "Permissions")
    }

    private enum Workspace {
        case displayed(OverlayScreenEntry)
        case hidden(OverlayHiddenWorkspace)
    }

    private func addWorkspace(_ workspace: Workspace, to menu: NSMenu) {
        let tag: String
        let windows: [OverlayWindowEntry]
        let title: String
        switch workspace {
        case .displayed(let screen):
            tag = screen.workspaceTag
            windows = screen.windows
            let frame = screen.frame
            title = String(
                format: "Workspace \"%@\"  Screen %d  [%d×%d @ (%d,%d)]  · %d win",
                tag, screen.screenId, Int(frame.width), Int(frame.height),
                Int(frame.origin.x), Int(frame.origin.y), windows.count
            )
        case .hidden(let hidden):
            tag = hidden.tag
            windows = hidden.windows
            title = "Workspace \"\(tag)\"  (hidden)  · \(windows.count) win"
        }

        let item = action(title, #selector(viewWorkspaceClicked(_:)))
        item.representedObject = tag
        let submenu = NSMenu()
        item.submenu = submenu
        menu.addItem(item)

        if windows.isEmpty { submenu.addNote("(no windows)") }
        // Each window appears both in the submenu and directly below its workspace.
        for window in windows {
            submenu.addItem(makeWindowItem(window))
            let row = makeWindowItem(window)
            row.indentationLevel = 1
            menu.addItem(row)
        }
    }

    private func makeWindowItem(_ w: OverlayWindowEntry) -> NSMenuItem {
        let item = action(titleForWindow(w), #selector(focusWindowClicked(_:)))
        // Encode (windowId, pid) in representedObject as an NSArray
        item.representedObject = [NSNumber(value: w.windowId),
                                  NSNumber(value: w.pid)]
        if w.isFocused {
            item.state = .on
        }
        return item
    }

    private func titleForWindow(_ w: OverlayWindowEntry) -> String {
        let app   = w.appName ?? "?"
        let title = w.title.map { String($0.prefix(80)) } ?? ""
        let marker: String
        if w.isFocused && w.isFloating {
            marker = "● ⊕ "
        } else if w.isFocused {
            marker = "● "
        } else if w.isFloating {
            marker = "⊕ "
        } else {
            marker = "  "
        }
        let body = title.isEmpty ? app : "\(app) — \(title)"
        return "\(marker)\(body)  [wid=\(w.windowId) pid=\(w.pid)]"
    }

    // MARK: - Actions

    @objc private func toggleWhatsUpMonitoring(_ sender: NSMenuItem) {
        // A menu left open past expiry still offers Stop. It must not start another interval.
        if sender.state == .on {
            onSetWhatsUpMonitoring?(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Share your screen text for one hour?"
        alert.informativeText = """
            While you are idle, mcmonad sends workspace names, app names, window titles, identifiers and excerpts of recognised text to OpenAI through Codex. If Codex gives no answer, Claude sends them to Anthropic. This includes covered windows and hidden workspaces.

            Each time you ask for What's up, the timer gains 15 minutes. A forced refresh can send updates right away. Background refreshes never add time.

            Monitoring stops when time runs out, when you turn it off here or when mcmonad-core restarts. Stopping clears summaries and cannot recall data already sent.
            """
        alert.addButton(withTitle: "Start for 1 hour")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { onSetWhatsUpMonitoring?(true) }
    }

    @objc private func toggleDebugClicked(_ sender: Any?) {
        onToggleDebugOverlays?()
    }

    @objc private func openPrivacyClicked(_ sender: Any?) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func startAwakeClicked(_ sender: NSMenuItem) {
        guard let length = sender.representedObject as? String else { return }
        awake?.start(length: length)
    }

    @objc private func stopAwakeClicked(_ sender: Any?) {
        awake?.stop()
    }

    @objc private func openLoginItemsClicked(_ sender: Any?) {
        AwakeController.openLoginItems()
    }

    @objc private func copyAuditClicked(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(PermissionAudit.report(), forType: .string)
    }

    @objc private func searchWindowsClicked(_ sender: Any?) {
        onSearchWindows?()
    }

    @objc private func focusWindowClicked(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let arr  = item.representedObject as? [NSNumber],
              arr.count == 2 else { return }
        let wid = arr[0].uint32Value
        let pid = arr[1].int32Value
        onFocusWindow?(wid, pid)
    }

    @objc private func viewWorkspaceClicked(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let tag = item.representedObject as? String else { return }
        onViewWorkspace?(tag)
    }
}

private extension NSMenu {
    func addNote(_ title: String) {
        addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
    }

    func addSubmenu(_ submenu: NSMenu, titled title: String) {
        addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
    }
}
