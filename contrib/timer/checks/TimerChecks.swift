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
        _ = NSApplication.shared
        var events: [TimerEvent] = []
        let controller = TimerController { events.append($0) }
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
        for index in [2, 3, 5] {
            let item = rows[index]
            try #require(item.target != nil && item.action != nil && item.isEnabled)
            menu.performActionForItem(at: index)
        }
        let single = try #require(rows[2].target as? NSObject)
        let cancel = try #require(rows[2].action)
        _ = single.perform(cancel, with: rows[5])
        rows[2].representedObject = nil
        _ = single.perform(cancel, with: rows[2])
        #expect(events == [.cancel(id: 8), .cancel(id: 7), .cancelAll])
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
        var events: [TimerEvent] = []
        let controller = TimerController { events.append($0) }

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
        // Merely sharing a card or a selector with the real Dismiss button
        // does not give a different control authority to consume the timer.
        let unrelated = NSButton()
        unrelated.target = controller
        unrelated.action = fresh[3].action
        fresh[3].superview?.addSubview(unrelated)
        try invoke(unrelated)
        old[2].isEnabled = true
        try invoke(old[2])
        #expect(events.isEmpty)
        let dismiss = try #require(fresh[3].action)
        _ = controller.perform(dismiss, with: nil)
        _ = controller.perform(dismiss, with: NSMenuItem())
        fresh[3].target = nil
        _ = controller.perform(dismiss, with: fresh[3])
        fresh[3].target = controller
        fresh[3].action = nil
        _ = controller.perform(dismiss, with: fresh[3])
        fresh[3].action = dismiss
        #expect(events.isEmpty)
        try invoke(fresh[2])
        try invoke(fresh[3])
        try invoke(old[0])
        #expect(events == [
            .jump(label: "tea", workspace: "3"),
            .snooze(seconds: 120, label: "tea", workspace: "3"),
            .snooze(seconds: 300, label: "", workspace: "2"),
        ])

        let other = try buttons(current)
        try #require(other.count == 4)
        try invoke(other[1])
        let unknown = try buttons(#"{"id":7,"label":"new","fireAt":1,"workspace":""}"#)
        try #require(unknown.map(\.title) == ["Snooze 5 min", "Dismiss"])
        try invoke(unknown[1])
        #expect(events.suffix(2) == [
            .jump(label: "tea", workspace: "3"),
            .dismiss(label: "new", workspace: ""),
        ])
    }

    @Test static func timerEventsEncodeWireFormatAndControllerReleases() throws {
        func wire(_ event: TimerEvent) throws -> [String: Any] {
            let data = try JSONEncoder().encode(IPCEvent.timer(event))
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let fired = try wire(.fired(id: 5))
        #expect(fired["event"] as? String == "timer-fired" && fired["id"] as? Int == 5 && fired.count == 2)
        let cancel = try wire(.cancel(id: 6))
        #expect(cancel["event"] as? String == "timer-cancel" && cancel["id"] as? Int == 6 && cancel.count == 2)
        let cancelAll = try wire(.cancelAll)
        #expect(cancelAll["event"] as? String == "timer-cancel-all" && cancelAll.count == 1)
        let snooze = try wire(.snooze(seconds: 30, label: "tea", workspace: "3"))
        #expect(snooze["event"] as? String == "timer-snooze" && snooze["seconds"] as? Double == 30
            && snooze["label"] as? String == "tea" && snooze["workspace"] as? String == "3" && snooze.count == 4)
        let jump = try wire(.jump(label: "tea", workspace: "3"))
        #expect(jump["event"] as? String == "timer-jump" && jump["label"] as? String == "tea"
            && jump["workspace"] as? String == "3" && jump.count == 3)
        let dismiss = try wire(.dismiss(label: "tea", workspace: "3"))
        #expect(dismiss["event"] as? String == "timer-dismiss" && dismiss["label"] as? String == "tea"
            && dismiss["workspace"] as? String == "3" && dismiss.count == 3)

        weak var released: TimerController?
        try autoreleasepool {
            let menu = NSMenu()
            let transient = TimerController { _ in }
            transient.rebuild(menu, running: try [timer(legacy)], now: 0)
            released = transient
        }
        #expect(released == nil)
    }
}
