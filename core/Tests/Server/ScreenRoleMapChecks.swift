@testable import MCWindowModel
@testable import MCWindowServer
import CoreGraphics
import Foundation
import Testing

enum ScreenRoleMapChecks {
    @Test static func assignRoles() {
        let main  = AttachedDisplay(uuid: "M", name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), isMain: true)
        let right = AttachedDisplay(uuid: "R", name: "LG", frame: CGRect(x: 1728, y: -200, width: 2560, height: 1440), isMain: false)
        let left  = AttachedDisplay(uuid: "L", name: "Dell", frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), isMain: false)
        let above = AttachedDisplay(uuid: "A", name: "iPad", frame: CGRect(x: 200, y: -1200, width: 1366, height: 1024), isMain: false)
        let farRight = AttachedDisplay(uuid: "FR", name: "iPad 2", frame: CGRect(x: 4300, y: 0, width: 1366, height: 1024), isMain: false)

        // Empty list produces no roles; missing isMain falls back to the first display.
        #expect(ScreenRoleMap.assign(explicit: ["M": .primary], displays: []).isEmpty)
        let noMain = AttachedDisplay(uuid: "N", name: "External", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: false)
        #expect(ScreenRoleMap.assign(explicit: [:], displays: [noMain, right]) == ["N": .primary, "R": .secondary])

        // The educated guess.
        let guessed = ScreenRoleMap.assign(explicit: [:], displays: [left, main, right, above, farRight])
        #expect(guessed == ["M": .primary, "R": .secondary, "L": .tertiary, "A": .auxPrimary, "FR": .auxSecondary], "\(guessed)")

        // A lone laptop is primary; two displays get primary and secondary/tertiary by side.
        #expect(ScreenRoleMap.assign(explicit: [:], displays: [main]) == ["M": .primary])
        #expect(ScreenRoleMap.assign(explicit: [:], displays: [main, left]) == ["M": .primary, "L": .tertiary])

        // An explicit choice wins and displaces the guess; no role is held twice.
        let swapped = ScreenRoleMap.assign(explicit: ["L": .secondary], displays: [left, main, right])
        #expect(swapped["L"] == .secondary && swapped["M"] == .primary && swapped["R"] == .tertiary, "\(swapped)")
        let allRoles = swapped.values.map(\.rawValue).sorted()
        #expect(Set(allRoles).count == allRoles.count)

        // Duplicate explicit role breaks ties deterministically by UUID order.
        let dup = ScreenRoleMap.assign(explicit: ["R": .secondary, "L": .secondary], displays: [main, right, left])
        #expect(dup == ["M": .primary, "L": .secondary, "R": .tertiary], "\(dup)")

        // Explicit primary elsewhere: the main display takes the next free role.
        let movedPrimary = ScreenRoleMap.assign(explicit: ["R": .primary], displays: [main, right])
        #expect(movedPrimary == ["R": .primary, "M": .secondary], "\(movedPrimary)")

        // The laptop chosen as secondary beside a home primary leads a setup
        // without that primary: the display to its right becomes secondary,
        // while explicit picks on other attached displays stay honoured.
        let home: [String: ScreenRole] = ["H": .primary, "M": .secondary]
        let homeScreen = AttachedDisplay(uuid: "H", name: "Dell", frame: CGRect(x: -3840, y: 0, width: 3840, height: 2160), isMain: false)
        let atHome = ScreenRoleMap.assign(explicit: home, displays: [homeScreen, main])
        #expect(atHome == ["H": .primary, "M": .secondary], "\(atHome)")
        let away = ScreenRoleMap.assign(explicit: home, displays: [main, right])
        #expect(away == ["M": .primary, "R": .secondary], "\(away)")
        let awayWithPick = ScreenRoleMap.assign(explicit: ["H": .primary, "M": .secondary, "R": .tertiary], displays: [main, right])
        #expect(awayWithPick == ["M": .primary, "R": .tertiary], "\(awayWithPick)")
        let alone = ScreenRoleMap.assign(explicit: home, displays: [main])
        #expect(alone == ["M": .primary], "\(alone)")

        // A lone display above or below the main one takes the free side
        // roles before any auxiliary one; with a side display beside it, it
        // keeps the role it would have had.
        let below = AttachedDisplay(uuid: "B", name: "MSI", frame: CGRect(x: -94, y: 1117, width: 1920, height: 1080), isMain: false)
        #expect(ScreenRoleMap.assign(explicit: [:], displays: [main, below]) == ["M": .primary, "B": .secondary])
        let stacked = ScreenRoleMap.assign(explicit: [:], displays: [main, above, below])
        #expect(stacked["M"] == .primary && Set([stacked["A"], stacked["B"]]) == Set([.secondary, .tertiary]), "\(stacked)")
        #expect(ScreenRoleMap.assign(explicit: [:], displays: [main, right, below]) == ["M": .primary, "R": .secondary, "B": .tertiary])
        #expect(ScreenRoleMap.assign(explicit: ["B": .auxPrimary], displays: [main, below]) == ["M": .primary, "B": .auxPrimary])

        // A stale explicit entry for a detached display changes nothing.
        #expect(ScreenRoleMap.assign(explicit: ["gone": .secondary], displays: [main, right]) == ["M": .primary, "R": .secondary])

        // More displays than roles: the farthest stay unmapped rather than share.
        let seven = (0..<7).map { i in AttachedDisplay(uuid: "d\(i)", name: "", frame: CGRect(x: CGFloat(i) * 1000, y: 0, width: 900, height: 900), isMain: i == 0) }
        let many = ScreenRoleMap.assign(explicit: [:], displays: seven)
        #expect(many.count == ScreenRole.allCases.count && many["d6"] == nil, "\(many)")

        // Setting a role takes it from whoever had it.
        let set = ScreenRoleMap.setting(.secondary, for: "L", in: ["R": .secondary, "M": .primary])
        #expect(set == ["L": .secondary, "M": .primary], "\(set)")

        // Wire names match the brain's.
        #expect(ScreenRole.allCases.map(\.rawValue) == ["primary", "secondary", "tertiary", "aux-primary", "aux-secondary", "aux-tertiary"])
    }

    @Test @MainActor static func convertsAppKitFramesToTopLeft() {
        let empty = DisplayManager { [] }
        #expect(empty.attachedDisplays().isEmpty)

        // Use the full height of the first screen as the top-left origin.
        let manager = DisplayManager {
            [
                (uuid: "M", name: "Built-in",
                 frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                 visible: CGRect(x: 0, y: 60, width: 1728, height: 1020)),
                (uuid: "R", name: "Studio",
                 frame: CGRect(x: 1728, y: -323, width: 2560, height: 1440),
                 visible: CGRect(x: 1728, y: -323, width: 2560, height: 1415)),
                (uuid: "A", name: "Above",
                 frame: CGRect(x: -100, y: 1117, width: 1920, height: 1080),
                 visible: CGRect(x: -100, y: 1117, width: 1920, height: 1055)),
            ]
        }
        #expect(manager.attachedDisplays() == [
            AttachedDisplay(uuid: "M", name: "Built-in", frame: CGRect(x: 0, y: 37, width: 1728, height: 1020), isMain: true),
            AttachedDisplay(uuid: "R", name: "Studio", frame: CGRect(x: 1728, y: 25, width: 2560, height: 1415), isMain: false),
            AttachedDisplay(uuid: "A", name: "Above", frame: CGRect(x: -100, y: -1055, width: 1920, height: 1055), isMain: false),
        ])
    }

    @Test @MainActor static func displayManagerPersistsRolesAndReadsDisplaysFresh() throws {
        @MainActor final class Probe {
            var screens: [DisplayManager.RawScreen]
            var reported: [[ScreenInfo]] = []
            init(_ screens: [DisplayManager.RawScreen]) { self.screens = screens }
        }

        let suite = "mcmonad-display-checks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Keep valid choices alongside unknown or malformed preferences.
        defaults.set(["R": "primary", "future": "quaternary", "bad": 42] as [String: Any], forKey: "screenRoles")

        let mainRaw: DisplayManager.RawScreen = (
            uuid: "M", name: "Built-in",
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            visible: CGRect(x: 0, y: 0, width: 1728, height: 1080)
        )
        let rightRaw: DisplayManager.RawScreen = (
            uuid: "R", name: "LG",
            frame: CGRect(x: 1728, y: -323, width: 2560, height: 1440),
            visible: CGRect(x: 1728, y: -323, width: 2560, height: 1440)
        )
        let main = AttachedDisplay(uuid: "M", name: "Built-in", frame: CGRect(x: 0, y: 37, width: 1728, height: 1080), isMain: true)
        let right = AttachedDisplay(uuid: "R", name: "LG", frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), isMain: false)
        let probe = Probe([mainRaw, rightRaw])
        let manager = DisplayManager(defaults: defaults) { probe.screens }
        manager.onScreensChanged = { probe.reported.append($0) }

        #expect(manager.assignedDisplays().map(\.0) == [main, right])
        #expect(manager.assignedDisplays().map(\.1) == [.secondary, .primary])

        let initial = manager.currentScreens()
        #expect(initial.map(\.screenId) == [0, 1])
        #expect(initial.map(\.uuid) == ["M", "R"])
        #expect(initial.map(\.frame) == [main.frame, right.frame])
        #expect(initial.map(\.role) == [.secondary, .primary])

        // Reassigning persists under `screenRoles` and reports updated screens.
        manager.assign(.primary, to: "M")
        #expect(defaults.dictionary(forKey: "screenRoles") as? [String: String] == ["M": "primary"])
        #expect(probe.reported.count == 1)
        #expect(probe.reported.last?.map(\.role) == [.primary, .secondary])

        // Fresh manager reads persisted picks; fresh display readings are never cached.
        let reloaded = DisplayManager(defaults: defaults) { probe.screens }
        #expect(reloaded.currentScreens().map(\.role) == [.primary, .secondary])

        // Screens beyond the six roles stay visible to the brain as auxTertiary.
        probe.screens = (0..<7).map { i in
            let rect = CGRect(x: CGFloat(i) * 1000, y: 0, width: 900, height: 900)
            return (uuid: "d\(i)", name: "D\(i)", frame: rect, visible: rect)
        }
        #expect(reloaded.assignedDisplays().count == ScreenRole.allCases.count)
        let overflow = reloaded.currentScreens()
        #expect(overflow.map(\.screenId) == Array(0..<7))
        #expect(overflow.last?.uuid == "d6" && overflow.last?.role == .auxTertiary)
    }
}
