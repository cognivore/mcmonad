import MCWindowModel
import MCAsk
import MCAwake
import MCNotice
import AppKit

// AI-assisted update (the "Questions to Claude" submenu, addAsks; Codex
// first, Claude as fallback): model claude-opus-5-5; reasoning effort
// unavailable (not exposed by the harness).
// AI-assisted update (Keep awake: addAwake, its actions, and "Open Login
// Items…" under Permissions): model claude-opus-5-5; reasoning effort
// unavailable (not exposed by the harness).

@MainActor
package protocol MenuServices: DesktopActions {
    var awake: AwakeController? { get }
    var screenIndexStatus: String? { get }
    var monitoringMinutes: Int? { get }
    var recentAsks: ([Ask.Receipt], Ask.Retention)? { get }
    func setMonitoring(_ enabled: Bool)
    func toggleDebug()
}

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
    private lazy var statusBar = StatusBarSlot(delegate: self)
    private let desktop: any MenuServices
    private let searchWindows: () -> Void

    package init(desktop: any MenuServices, searchWindows: @escaping () -> Void) {
        self.desktop = desktop
        self.searchWindows = searchWindows
        super.init()
    }

    package func setup() {
        statusBar.show()
        refreshIcon()
    }

    /// Redraws the per-screen tag icon from the latest cached snapshot.
    /// Call after every overlay-snapshot push and every screen-count change.
    package func refreshIcon() {
        guard let button = statusBar.button else { return }
        let screens = desktop.snapshot?.screens ?? []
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
        let execIcon = (ProcessInfo.processInfo.arguments[0] as NSString)
            .deletingLastPathComponent + "/../Resources/MenuBarIcon.png"
        let paths = [Bundle.main.path(forResource: "MenuBarIcon", ofType: "png"), execIcon].compactMap { $0 }
        if let icon = paths.lazy.compactMap(NSImage.init(contentsOfFile:)).first {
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

    func rebuild(menu: NSMenu, audit: () -> [PermissionAudit.Line]) {
        menu.removeAllItems()
        let snapshot = desktop.snapshot

        menu.addNote("mcmonad")
        let minutes = desktop.monitoringMinutes
        let title = minutes.map { "Turn off What's up · \($0) min left" } ?? "Turn on What's up for 1 hour…"
        menu.addAction(title, for: self, checked: minutes != nil) { $0.toggleMonitoring(stopping: minutes != nil) }
        if let status = desktop.screenIndexStatus {
            menu.addNote("Screen index: \(status)")
        }
        if let (receipts, retention) = desktop.recentAsks {
            addAsks(receipts, retention: retention, to: menu)
        }
        if let awake = desktop.awake { addAwake(awake, to: menu) }
        menu.addItem(.separator())
        menu.addAction("Search windows…", for: self) { $0.searchWindows() }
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

        menu.addAction("Debug frame overlays", for: self, checked: snapshot?.debugOverlays == true) {
            $0.desktop.toggleDebug()
        }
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
        let sub = menu.addSubmenu(title)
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
    }

    /// "Keep awake": the running session's line and Stop, or the lengths
    /// to start one with. Everything shown is awake's own words.
    private func addAwake(_ awake: AwakeController, to menu: NSMenu) {
        let report = awake.isRunning ? awake.report : nil
        let title = awake.isRunning
            ? "Keep awake: \(report?.line ?? "starting…")\(report?.warning == nil ? "" : " ⚠")"
            : "Keep awake"
        let sub = menu.addSubmenu(title)
        if awake.isRunning {
            if let warning = report?.warning { sub.addNote("⚠ \(warning)") }
            if let holders = report?.holders, !holders.isEmpty {
                sub.addNote("Also keeping the Mac awake:")
                for h in holders { sub.addNote("   \(h.process) (pid \(h.pid)): \(h.what)") }
            }
            sub.addItem(.separator())
            sub.addAction("Stop (normal sleep comes back)", for: self) { $0.desktop.awake?.stop() }
        } else {
            sub.addNote("Locked and dark with the lid closed; then the Mac sleeps")
            sub.addNote("Or type “awake 2h” in the launcher")
            for choice in AwakeController.choices {
                sub.addAction(choice.title, for: self) { $0.desktop.awake?.start(length: choice.length) }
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
            sub.addAction("Open Login Items…", for: self) { _ in AwakeController.openLoginItems() }
        }
    }

    private func addPermissions(_ lines: [PermissionAudit.Line], to menu: NSMenu) {
        let missing = lines.contains { $0.ok == false }
        let submenu = menu.addSubmenu(missing ? "Permissions ⚠" : "Permissions")
        for line in lines {
            let mark = switch line.ok {
            case true?:  "✓ "
            case false?: "✗ "
            case nil:    "   "
            }
            submenu.addNote("\(mark)\(line.label): \(line.value)")
        }
        submenu.addItem(.separator())
        submenu.addAction("Open Privacy & Security…", for: self) { _ in
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                NSWorkspace.shared.open(url)
            }
        }
        if desktop.awake != nil {
            submenu.addAction("Open Login Items…", for: self) { _ in AwakeController.openLoginItems() }
        }
        submenu.addAction("Copy audit", for: self) { _ in
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(PermissionAudit.report(), forType: .string)
        }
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

        let submenu = menu.addAction(title, for: self) { $0.desktop.view(tag) }.addSubmenu()
        if windows.isEmpty { submenu.addNote("(no windows)") }
        // Each window appears both in the submenu and directly below its workspace.
        for window in windows {
            let title = titleForWindow(window)
            let id = window.windowId, pid = window.pid
            for (list, depth) in [(submenu, 0), (menu, 1)] {
                list.addAction(title, for: self, checked: window.isFocused, indentation: depth) {
                    $0.desktop.focus(id, pid)
                }
            }
        }
    }

    private func titleForWindow(_ w: OverlayWindowEntry) -> String {
        let app   = w.appName ?? "?"
        let title = w.title.map { String($0.prefix(80)) } ?? ""
        let marker = switch (w.isFocused, w.isFloating) {
        case (true, true):   "● ⊕ "
        case (true, false):  "● "
        case (false, true):  "⊕ "
        case (false, false): "  "
        }
        let body = title.isEmpty ? app : "\(app) — \(title)"
        return "\(marker)\(body)  [wid=\(w.windowId) pid=\(w.pid)]"
    }

    // MARK: - Actions

    private func toggleMonitoring(stopping: Bool) {
        // A menu left open past expiry still offers Stop. It must not start another interval.
        if stopping {
            desktop.setMonitoring(false)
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
        if alert.runModal() == .alertFirstButtonReturn { desktop.setMonitoring(true) }
    }
}
