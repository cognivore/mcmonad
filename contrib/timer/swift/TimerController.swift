import MCNotice
import MCWindowModel
import AppKit
import os

/// The menu-bar countdown timer widget.
///
/// Timer *state* lives in the Haskell brain — the list of running timers,
/// their ids, labels, fire times, and origin workspaces are owned there,
/// persisted across Mod-q / launchd restart, and pushed here as a
/// `set-timers` command (`setTimers`). This controller is the *renderer +
/// clock*: it owns an `NSStatusItem` (separate from the workspace
/// indicator) that shows the soonest countdown live (e.g. "⏱ 14:32"), and
/// fires the "time's up" reminder when a deadline passes. It never invents
/// or mutates timer state on its own — every user action (start, snooze,
/// cancel, jump) is reported back over IPC and returns as a fresh
/// `setTimers`.
///
/// Timers are driven by a single 1-second tick rather than one
/// `scheduledTimer` per countdown: the tick both refreshes the displayed
/// remaining time and fires any timer whose `fireAt` has passed. Fire is
/// detected against the absolute epoch `fireAt`, so a timer fires at the
/// correct wall-clock moment even if it was restored mid-flight after a
/// restart (and fires immediately if its deadline already passed while
/// mcmonad was down).
///
/// On fire: a system sound plays and a transient, non-activating HUD panel
/// announces "time's up" with Snooze / Jump-to-workspace / Peek / Dismiss. We
/// deliberately avoid `UNUserNotificationCenter` (which needs a
/// fully-registered bundle + entitlements that a bare, directly-exec'd
/// daemon binary doesn't reliably have) — the sound + HUD path works
/// regardless of how the daemon was launched.
@MainActor
package final class TimerController: NSObject, NSMenuDelegate {
    private static let logger = Logger(
        subsystem: "com.mcmonad.core",
        category: "Timer"
    )

    private let send: (TimerEvent) -> Void

    // MARK: - State (mirror of the brain's authoritative list)

    private lazy var statusBar = StatusBarSlot(delegate: self)
    /// The full timer list as last pushed by the brain.
    private var timers: [TimerSpec] = []
    /// Ids we've already fired this daemon session. Guards against a timer
    /// re-firing in the window between our fire (which optimistically leaves
    /// it in `timers`) and the brain's next `setTimers` removing it. Pruned
    /// to the ids actually present whenever a list arrives, so monotonic ids
    /// keep it bounded and never block a genuinely-new timer.
    private var firedIds: Set<Int> = []
    private var tick: Timer?

    /// Fired-timer reminders, oldest first. Each stays up until the user clicks
    /// Dismiss, Snooze, or Jump — a missed timer must never silently vanish.
    /// Relaid out on add/remove so the stack has no gaps.
    // A card can outlive the brain's running timer. Its own panel identifies
    // it and its immutable timer still carries the original workspace.
    private typealias Binding = (button: NSButton, events: [TimerEvent])
    private var reminders: [(panel: NSPanel, actions: [Binding])] = []

    private static let reminderWidth: CGFloat = 480
    private static let reminderHeight: CGFloat = 92
    private static let reminderGap: CGFloat = 10
    private static let snoozeSeconds: TimeInterval = 5 * 60

    package init(send: @escaping (TimerEvent) -> Void) {
        self.send = send
        super.init()
    }

    // MARK: - Public API (driven by the brain)

    /// Replace the rendered timer list with the brain's authoritative one.
    /// Idempotent: an empty list tears the widget down; a non-empty list
    /// (re)creates the status item and tick. Called on startup (to resume
    /// restored timers) and after every brain-side timer mutation.
    package func setTimers(_ list: [TimerSpec]) {
        self.timers = list
        // Drop fired-id bookkeeping for timers no longer in the list.
        firedIds.formIntersection(list.map(\.id))
        // Reconcile a rare cross-restart race: a timer the brain still
        // considers pending that we already fired (our fired-notice was lost
        // because the brain was mid-restart). Re-report it so the brain drops
        // it; we don't re-show the reminder (it already fired once).
        for t in list where firedIds.contains(t.id) {
            send(.fired(id: t.id))
        }
        updateDisplay()
    }

    /// Timers not yet fired — what the menubar counts down and the tick fires.
    private var pending: [TimerSpec] {
        timers.filter { !firedIds.contains($0.id) }
    }

    // MARK: - Tick / fire

    private func onTick() {
        let now = Date().timeIntervalSince1970
        for t in timers where t.fireAt <= now && !firedIds.contains(t.id) {
            firedIds.insert(t.id)
            Self.logger.info("timer #\(t.id) fired: \(t.label, privacy: .private)")
            playSound()
            prepareReminder(t).orderFrontRegardless()
            // Tell the brain so it drops the timer from persisted state; the
            // brain answers with a fresh setTimers that no longer carries it.
            send(.fired(id: t.id))
        }
        updateDisplay()
    }

    // MARK: - Status item + display

    private func updateDisplay() {
        let p = pending
        guard let soonest = p.min(by: { $0.fireAt < $1.fireAt }) else {
            tick?.invalidate()
            tick = nil
            statusBar.hide()
            return
        }
        if tick == nil {
            tick = Timer.repeating(for: self) { $0.onTick() }
        }
        let remaining = max(0, soonest.fireAt - Date().timeIntervalSince1970)
        var title = "⏱ " + Self.format(remaining)
        if p.count > 1 { title += " +\(p.count - 1)" }
        statusBar.show(title: title)
    }

    /// Round up so the last visible second is "0:01", not a flash of "0:00".
    static func format(_ remaining: TimeInterval) -> String {
        guard let secs = Int(exactly: remaining.rounded(.up)), secs >= 0 else { return "Time out of range" }
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%lld:%02lld:%02lld", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Menu

    package func menuWillOpen(_ menu: NSMenu) {
        rebuild(menu, running: pending, now: Date().timeIntervalSince1970)
    }

    func rebuild(_ menu: NSMenu, running: [TimerSpec], now: TimeInterval) {
        menu.removeAllItems()
        menu.addNote("Timers")
        menu.addItem(.separator())

        if running.isEmpty {
            menu.addNote("(none running)")
            return
        }

        for t in running.sorted(by: { $0.fireAt < $1.fireAt }) {
            let remaining = max(0, t.fireAt - now)
            let name = t.label.isEmpty ? "Timer" : t.label
            let suffix = t.workspace.isEmpty ? "" : "  ·  \(t.workspace)"
            let id = t.id
            menu.addAction("\(Self.format(remaining))  —  \(name)\(suffix)", for: self) { $0.send(.cancel(id: id)) }
        }

        menu.addItem(.separator())
        menu.addAction("Cancel all", for: self) { $0.send(.cancelAll) }
    }

    // MARK: - Feedback (sound + HUD)

    private func playSound() {
        if let sound = NSSound(named: NSSound.Name("Glass")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    /// Prepare a persistent reminder card for a fired timer. Unlike a toast it does
    /// NOT auto-dismiss: a missed timer stays on screen, stacked under any other
    /// fired reminders, until the user clicks Dismiss, Snooze, or Jump. The card
    /// is a non-activating `popUpMenu`-level HUD, so it floats above other
    /// windows, takes clicks on its buttons without stealing focus, and is
    /// ignored by the tiling engine (its window level is outside the managed
    /// {0,3,8} set).
    func prepareReminder(_ timer: TimerSpec) -> NSPanel {
        let workspace = timer.workspace
        let trimmed = timer.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "Timer" : trimmed

        let (panel, container) = HUDPanel.make(
            size: NSSize(width: Self.reminderWidth, height: Self.reminderHeight),
            cornerRadius: 14,
            interaction: .buttons,
            borderColor: NSColor.systemOrange.withAlphaComponent(0.55)
        )

        let message = NSTextField(labelWithString: "⏰  \(title) — time's up")
        message.font = .systemFont(ofSize: 18, weight: .medium)
        message.textColor = .labelColor
        message.alignment = .center
        message.lineBreakMode = .byTruncatingTail
        message.frame = NSRect(x: 16, y: Self.reminderHeight - 44,
                               width: Self.reminderWidth - 32, height: 28)
        container.addSubview(message)

        // Snooze · Jump · Peek · Dismiss. Jump and Peek need a recorded origin;
        // the brain always stamps the current tag on new timers.
        func snooze(_ seconds: TimeInterval) -> TimerEvent {
            .snooze(seconds: seconds, label: timer.label, workspace: workspace)
        }
        var buttons: [(title: String, events: [TimerEvent], toolTip: String?)] = [
            ("Snooze 5 min", [snooze(Self.snoozeSeconds)], nil),
        ]
        if !workspace.isEmpty {
            let jump = TimerEvent.jump(label: timer.label, workspace: workspace)
            let peek = Self.validDuration(timer.durationSec)
            let tip = peek.map { "Jump to \(workspace) and restart this timer for \(Self.format($0))" }
                ?? "This older timer has no saved duration. Use Snooze or start a new timer."
            buttons.append(("Jump to \(workspace)", [jump], "Switch to the workspace this timer was started from"))
            buttons.append(("Peek", peek.map { [jump, snooze($0)] } ?? [], tip))
        }
        buttons.append(("Dismiss", [.dismiss(label: timer.label, workspace: workspace)], nil))

        let gap: CGFloat = 8
        let buttonW = (Self.reminderWidth - 32 - CGFloat(buttons.count - 1) * gap) / CGFloat(buttons.count)
        let actions = buttons.enumerated().map { i, spec -> Binding in
            let button = NSButton(frame: NSRect(x: 16 + CGFloat(i) * (buttonW + gap), y: 14,
                                                width: buttonW, height: 30))
            button.bezelStyle = .rounded
            button.title = spec.title
            button.toolTip = spec.toolTip
            button.isEnabled = !spec.events.isEmpty
            button.target = self
            button.action = #selector(respond(_:))
            container.addSubview(button)
            return (button, spec.events)
        }

        reminders.append((panel, actions))
        relayoutReminders()
        return panel
    }

    /// Re-stack reminder cards from a fixed top-centre anchor so dismissing one
    /// closes the gap. Newest cards sit lower in the stack.
    private func relayoutReminders() {
        HUDPanel.stack(reminders.map(\.panel), anchor: .topCenter(topFraction: 0.12), gap: Self.reminderGap)
    }

    private nonisolated static func validDuration(_ seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds > 0, Int(exactly: seconds.rounded(.up)) != nil else { return nil }
        return seconds
    }

    @objc private func respond(_ control: Any?) {
        guard let sender = control as? NSButton, sender.isEnabled,
              sender.target === self, sender.action == #selector(respond(_:)),
              let index = reminders.firstIndex(where: { $0.panel === sender.window }),
              let choice = reminders[index].actions.first(where: { $0.button === sender }),
              !choice.events.isEmpty else { return }
        reminders.remove(at: index).panel.orderOut(nil)
        relayoutReminders()
        for event in choice.events { send(event) }
    }
}
