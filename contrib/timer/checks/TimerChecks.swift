import AppKit
import MCWindowModel
import Testing
@testable import MCTimer

@MainActor
struct TimerChecks {
    private static func timer(_ json: String) throws -> TimerSpec {
        try JSONDecoder().decode(TimerSpec.self, from: Data(json.utf8))
    }

    private static let current = #"{"id":7,"label":"tea","fireAt":3721.1,"workspace":"3","durationSec":120}"#
    private static let legacy = #"{"id":8,"label":"","fireAt":60.1,"workspace":"2"}"#

    @Test static func menuRoutesSortedTimersByIdentity() throws {
        let controller = TimerController()
        let menu = NSMenu()
        menu.autoenablesItems = false
        controller.menuWillOpen(menu)
        #expect(menu.items.map(\.title) == ["Timers", "", "(none running)"])
        #expect(menu.items.allSatisfy { $0.isSeparatorItem || !$0.isEnabled })

        controller.rebuild(menu, running: try [timer(current), timer(legacy)], now: 60)
        let rows = menu.items
        try #require(rows.count == 6)
        #expect(rows.map(\.title) == ["Timers", "", "0:01  —  Timer  ·  2",
                                     "1:01:02  —  tea  ·  3", "", "Cancel all"])
        #expect(rows[1].isSeparatorItem && rows[4].isSeparatorItem)
        var cancelled = [Int]()
        var all = 0
        controller.onCancel = { cancelled.append($0) }
        controller.onCancelAll = { all += 1 }
        for item in [rows[2], rows[3], rows[5]] {
            let action = try #require(item.action)
            try #require(item.target === controller && item.isEnabled)
            _ = controller.perform(action, with: item)
        }
        rows[2].representedObject = nil
        let cancel = try #require(rows[2].action)
        _ = controller.perform(cancel, with: rows[2])
        #expect(cancelled == [8, 7] && all == 1)
    }

    @Test static func timeBoundsAndLastSecond() {
        #expect(TimerController.format(.infinity) == "Time out of range")
        #expect(TimerController.format(Double(Int.max)) == "Time out of range")
        #expect(TimerController.format(0.01) == "0:01")
        #expect(TimerController.format(3660) == "1:01:00")
        #expect(TimerController.format(3_600 * 4_294_967_296) == "4294967296:00:00")
    }

    @Test static func hiddenCardsKeepOriginsAndIgnoreStaleButtons() throws {
        _ = NSApplication.shared
        let controller = TimerController()
        var events = [String]()
        controller.onJump = { events.append("jump \($0)@\($1)") }
        controller.onSnooze = { events.append("snooze \($0) \($1)@\($2)") }
        controller.onDismiss = { events.append("dismiss \($0)@\($1)") }

        // Exercise the real panel and selectors without ordering it on screen.
        func buttons(_ source: String) throws -> [NSButton] {
            let card = controller.prepareReminder(try timer(source))
            #expect(!card.isVisible && !card.ignoresMouseEvents && card.isFloatingPanel && card.becomesKeyOnlyIfNeeded)
            #expect(card.styleMask.contains(.nonactivatingPanel) && card.level == .popUpMenu)
            let content = try #require(card.contentView)
            return content.subviews.compactMap { $0 as? NSButton }
        }
        func invoke(_ button: NSButton) throws {
            let action = try #require(button.action)
            try #require(button.target === controller)
            _ = controller.perform(action, with: button)
        }

        let old = try buttons(legacy)
        let fresh = try buttons(current)
        try #require(old.map(\.title) == ["Snooze 5 min", "Jump to 2", "Peek", "Dismiss"])
        try #require(fresh.map(\.title) == ["Snooze 5 min", "Jump to 3", "Peek", "Dismiss"])
        #expect(!old[2].isEnabled && fresh[2].isEnabled)
        try invoke(old[2])
        #expect(events.isEmpty)
        try invoke(fresh[2])
        try invoke(fresh[3])
        try invoke(old[0])
        #expect(events == ["jump tea@3", "snooze 120.0 tea@3", "snooze 300.0 @2"])

        let other = try buttons(current)
        try #require(other.count == 4)
        try invoke(other[1])
        let unknown = try buttons(#"{"id":7,"label":"new","fireAt":1,"workspace":""}"#)
        try #require(unknown.map(\.title) == ["Snooze 5 min", "Dismiss"])
        try invoke(unknown[1])
        #expect(events.suffix(2) == ["jump tea@3", "dismiss new@"])
    }
}
