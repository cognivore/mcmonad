import AppKit
@testable import MCMenu
import MCWindowModel
import MCAwake
import MCAsk
import Testing

@MainActor
enum StatusBarChecks {
    private enum Action: Equatable {
        case setWhatsUpMonitoring(Bool)
        case searchWindows
        case toggleDebugOverlays
    }

    private final class Menu: MenuServices {
        var current: OverlaySnapshot?
        var reads = 0
        var snapshot: OverlaySnapshot? { reads += 1; return current }
        var awake: AwakeController?
        var screenIndexStatus: String?
        var monitoringMinutes: Int?
        var recentAsks: ([Ask.Receipt], Ask.Retention)?
        var focused: [UInt32] = []
        var tags: [String] = []
        var actions: [Action] = []

        func focus(_ id: UInt32, _ pid: Int32) {
            #expect(pid == 11)
            focused.append(id)
        }

        func view(_ tag: String) { tags.append(tag) }
        func setMonitoring(_ enabled: Bool) { actions.append(.setWhatsUpMonitoring(enabled)) }
        func toggleDebug() { actions.append(.toggleDebugOverlays) }
        func search() { actions.append(.searchWindows) }
    }

    @Test static func screenIconChangesOnlyWhenItsLabelsChange() throws {
        func display(_ x: Int, _ tag: String, _ active: Bool) throws -> OverlayScreenEntry {
            let raw = #"""
            {"screenId":0,"workspaceTag":"\#(tag)","isActive":\#(active),"frame":{"x":\#(x),"y":0,"w":12,"h":10},"windows":[]}
            """#
            return try JSONDecoder().decode(OverlayScreenEntry.self, from: Data(raw.utf8))
        }
        let source = Menu()
        let bar = StatusBarController(desktop: source, searchWindows: source.search)
        let a = try display(-1, "1", true)
        let b = try display(1, "作業", false)
        let initial = try #require(bar.changedIcon([a, b]))
        #expect(initial.isTemplate && initial.size.height == 18)
        #expect(bar.changedIcon([b, a]) == nil)
        let moved = try display(2, "1", true)
        #expect(bar.changedIcon([moved, b]) != nil)
        let focused = try display(1, "作業", true)
        #expect(bar.changedIcon([moved, focused]) != nil)
        let renamed = try display(1, "2", true)
        let base = try #require(bar.changedIcon([moved, renamed]))
        bar.updateWorkspace("1 †")
        let withMode = try #require(bar.changedIcon([moved, renamed]))
        #expect(withMode.size.width > base.size.width)
        #expect(bar.changedIcon([moved, renamed]) == nil)
        bar.updateWorkspace("1")
        #expect(bar.changedIcon([moved, renamed])?.size == base.size)
        #expect(bar.changedIcon([]) != nil)
        #expect(bar.changedIcon([moved, renamed]) != nil)
    }

    @Test static func windowLabelsPreserveFlagsAndWholeCharacters() throws {
        let title = String(repeating: "👩🏽‍💻", count: 80)
        let wire = #"""
        {"debugOverlays":false,"ignoredWindows":[],"screens":[],
         "hiddenWorkspaces":[{"tag":"A","windows":[
             {"windowId":1,"pid":11,"frame":{"x":0,"y":0,"w":1,"h":1}},
             {"windowId":2,"pid":11,"frame":{"x":0,"y":0,"w":1,"h":1},"isFocused":true,"title":""},
             {"windowId":3,"pid":11,"frame":{"x":0,"y":0,"w":1,"h":1},"isFloating":true,"title":"\#(title)X"},
             {"windowId":4,"pid":11,"frame":{"x":0,"y":0,"w":1,"h":1},"isFocused":true,"isFloating":true,
              "appName":"Notes","title":"Draft"}]}]}
        """#
        let source = Menu()
        source.current = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        let menu = NSMenu()
        let bar = StatusBarController(desktop: source, searchWindows: source.search)
        bar.rebuild(menu: menu) { [] }
        let root = try #require(menu.items.first { $0.title.hasPrefix("Workspace ") })
        let group = try #require(root.submenu)
        let labels = ["  ?  [wid=1 pid=11]", "● ?  [wid=2 pid=11]", "⊕ ? — \(title)  [wid=3 pid=11]",
                      "● ⊕ Notes — Draft  [wid=4 pid=11]"]
        #expect(group.items.map(\.title) == labels)
        #expect(menu.items.filter { $0.indentationLevel == 1 }.map(\.title) == labels)
    }

    @Test static func screenLabelsTruncatePointsWithoutNarrowingTheScreenId() throws {
        let wire = #"""
        {"debugOverlays":false,"ignoredWindows":[],"hiddenWorkspaces":[],
         "screens":[{"screenId":4294967297,"workspaceTag":"A","isActive":true,
                     "frame":{"x":-900.9,"y":1e30,"w":900.9,"h":700},"windows":[]}]}
        """#
        let source = Menu()
        source.current = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        let menu = NSMenu()
        let bar = StatusBarController(desktop: source, searchWindows: source.search)
        bar.rebuild(menu: menu) { [] }
        let row = try #require(menu.items.first { $0.title.hasPrefix("Workspace ") })
        #expect(row.title == "Workspace \"A\"  Screen 4294967297  [900×700 @ (-900,?)]  · 0 win")
    }

    @Test static func menuReplacesTheWaitingStateAndRoutesBothWindowRows() throws {
        // A detached menu. Never install a status item or query the host's grants.
        let menu = NSMenu()
        menu.autoenablesItems = false
        let waiting = StatusBarController(desktop: Menu()) { Issue.record("No search requested") }
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "|" : $0.title } }

        waiting.menuWillOpen(menu)
        #expect(titles(menu) == ["mcmonad", "Turn on What's up for 1 hour…", "|", "Search windows…", "|",
                                 "Waiting for state…", "|", "Debug frame overlays", "|", "Quit mcmonad-core"])
        let wire = #"""
        {"debugOverlays":true,"ignoredWindows":[],"hiddenWorkspaces":[{"tag":"B","windows":[]}],
         "screens":[{"screenId":2,"workspaceTag":"A","isActive":true,"frame":{"x":-900,"y":8,"w":900,"h":700},
         "windows":[{"windowId":4294967295,"pid":11,"frame":{"x":0,"y":0,"w":10,"h":10},
                     "appName":"Notes","title":"Draft","isFocused":true,"isFloating":true}]}]}
        """#
        let snapshot = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        let source = Menu()
        source.current = snapshot
        source.screenIndexStatus = "ready"
        source.monitoringMinutes = 9
        let bar = StatusBarController(desktop: source, searchWindows: source.search)
        bar.rebuild(menu: menu) { [.init(label: "Screen", value: "denied", ok: false)] }
        #expect(source.reads == 1)
        #expect(titles(menu) == [
            "mcmonad", "Turn off What's up · 9 min left", "Screen index: ready", "|", "Search windows…", "|",
            "DISPLAYED", "Workspace \"A\"  Screen 2  [900×700 @ (-900,8)]  · 1 win",
            "● ⊕ Notes — Draft  [wid=4294967295 pid=11]", "|", "HIDDEN", "Workspace \"B\"  (hidden)  · 0 win",
            "|", "Permissions ⚠", "Debug frame overlays", "|", "Quit mcmonad-core",
        ])
        let rows = menu.items
        try #require(rows.count == 17)
        for note in [rows[0], rows[2], rows[6], rows[10]] {
            #expect(!note.isEnabled && note.action == nil)
        }
        #expect(rows[1].state == .on && rows[14].state == .on)
        #expect(rows[16].action == #selector(NSApplication.terminate(_:)))
        #expect(rows[16].target == nil && rows[16].keyEquivalent == "q")
        let permissions = try #require(rows[13].submenu)
        #expect(titles(permissions) == ["✗ Screen: denied", "|", "Open Privacy & Security…", "Copy audit"])
        for workspace in [rows[7], rows[11]] {
            let handler = try #require(workspace.target as? NSObject)
            let selector = try #require(workspace.action)
            _ = handler.perform(selector, with: workspace)
        }
        let workspaceTarget = try #require(rows[7].target as? NSObject)
        let view = try #require(rows[7].action)
        rows[7].representedObject = 1
        _ = workspaceTarget.perform(view, with: rows[7])
        #expect(source.tags == ["A", "B"])
        let empty = try #require(rows[11].submenu?.items.first)
        #expect(empty.title == "(no windows)" && !empty.isEnabled)
        let child = try #require(rows[7].submenu?.items.first)
        #expect(child !== rows[8] && child.indentationLevel == 0 && rows[8].indentationLevel == 1)
        for row in [child, rows[8]] {
            #expect(row.state == .on && row.title == rows[8].title)
            let handler = try #require(row.target as? NSObject)
            let selector = try #require(row.action)
            _ = handler.perform(selector, with: row)
        }
        let childHandler = try #require(child.target as? NSObject)
        let childAction = try #require(child.action)
        rows[7].isEnabled = false
        _ = childHandler.perform(childAction, with: child)
        #expect(source.focused == [.max, .max])
        rows[7].isEnabled = true
        child.action = nil
        _ = childHandler.perform(childAction, with: child)
        child.action = childAction
        #expect(source.focused == [.max, .max])
        let focus = try #require(rows[8].action)
        let handler = try #require(rows[8].target as? NSObject)
        _ = handler.perform(focus, with: rows[7])
        _ = handler.perform(focus, with: nil)
        rows[8].representedObject = [NSNumber(value: 1)]
        _ = handler.perform(focus, with: rows[8])
        #expect(source.focused == [.max, .max])
        let nested = try #require(child.target as? NSObject)
        let nestedAction = try #require(child.action)
        menu.removeAllItems()
        _ = nested.perform(nestedAction, with: child)
        #expect(source.focused == [.max, .max])
        #expect(source.actions.isEmpty)
    }

    @Test static func menuRoutesActionsPermissionsWithoutWarningAndModeMarker() throws {
        _ = NSApplication.shared
        let menu = NSMenu()
        menu.autoenablesItems = false
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "|" : $0.title } }

        let wire = #"""
        {"debugOverlays":false,"ignoredWindows":[],"hiddenWorkspaces":[],
         "screens":[{"screenId":1,"workspaceTag":"1","isActive":true,"frame":{"x":0,"y":0,"w":800,"h":600},"windows":[]}]}
        """#
        let snapshot = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        let source = Menu()
        source.current = snapshot
        source.monitoringMinutes = 12
        let bar = StatusBarController(desktop: source, searchWindows: source.search)
        bar.rebuild(menu: menu) {
            [.init(label: "Accessibility", value: "granted", ok: true),
             .init(label: "Bundle", value: "/app", ok: nil)]
        }

        let rows = menu.items
        #expect(titles(menu) == [
            "mcmonad", "Turn off What's up · 12 min left", "|", "Search windows…", "|",
            "DISPLAYED", "Workspace \"1\"  Screen 1  [800×600 @ (0,0)]  · 0 win", "|",
            "Permissions", "Debug frame overlays", "|", "Quit mcmonad-core",
        ])
        #expect(rows[1].state == .on)
        #expect(rows[9].state == .off)

        let permissions = try #require(rows[8].submenu)
        #expect(titles(permissions) == [
            "✓ Accessibility: granted", "   Bundle: /app", "|", "Open Privacy & Security…", "Copy audit",
        ])
        for item in permissions.items.suffix(2) {
            #expect(item.target != nil && item.action != nil && item.isEnabled)
        }

        // A Stop command retains its meaning even when the interval expires while the menu is open.
        source.monitoringMinutes = nil
        for index in [1, 3, 9] {
            let row = rows[index]
            try #require(row.target != nil && row.action != nil)
            menu.performActionForItem(at: index)
        }
        let retired = try #require(rows[3].target as? NSObject)
        let selector = try #require(rows[3].action)
        rows[3].isEnabled = false
        _ = retired.perform(selector, with: rows[3])
        rows[3].isEnabled = true
        bar.rebuild(menu: menu) { [] }
        _ = retired.perform(selector, with: rows[3])
        #expect(source.actions == [.setWhatsUpMonitoring(false), .searchWindows, .toggleDebugOverlays])

        // Updating the mode marker before setup() stays a no-op without installing a status item.
        bar.updateWorkspace("1 \u{2020}")
        bar.updateWorkspace("1")

        weak var released: StatusBarController?
        let detached = NSMenu()
        detached.autoenablesItems = false
        autoreleasepool {
            let transient = StatusBarController(desktop: source) {
                Issue.record("A menu outlived its controller and delivered a command")
            }
            transient.rebuild(menu: detached) { [] }
            released = transient
        }
        #expect(released == nil)
        detached.performActionForItem(at: 3)
    }
}
