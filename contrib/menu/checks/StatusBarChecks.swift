import AppKit
@testable import MCMenu
import MCWindowModel
import Testing

@MainActor
enum StatusBarChecks {
    @Test static func menuReplacesTheWaitingStateAndRoutesBothWindowRows() throws {
        // A detached menu. Never install a status item or query the host's grants.
        let menu = NSMenu()
        menu.autoenablesItems = false
        let bar = StatusBarController()
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "|" : $0.title } }

        bar.menuWillOpen(menu)
        #expect(titles(menu) == ["mcmonad", "Turn on What's up for 1 hour…", "|", "Search windows…", "|",
                                 "Waiting for state…", "|", "Debug frame overlays", "|", "Quit mcmonad-core"])
        let wire = #"""
        {"debugOverlays":true,"ignoredWindows":[],"hiddenWorkspaces":[{"tag":"B","windows":[]}],
         "screens":[{"screenId":2,"workspaceTag":"A","isActive":true,"frame":{"x":-900,"y":8,"w":900,"h":700},
         "windows":[{"windowId":4294967295,"pid":11,"frame":{"x":0,"y":0,"w":10,"h":10},
                     "appName":"Notes","title":"Draft","isFocused":true,"isFloating":true}]}]}
        """#
        let snapshot = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        var reads = 0
        bar.snapshotProvider = { reads += 1; return snapshot }
        bar.monitoringMinutes = { 9 }
        bar.screenIndexStatus = { "ready" }
        bar.rebuild(menu: menu) { [.init(label: "Screen", value: "denied", ok: false)] }
        #expect(reads == 1)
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
        var tags: [String] = []
        bar.onViewWorkspace = { tags.append($0) }
        for workspace in [rows[7], rows[11]] {
            let selector = NSSelectorFromString("viewWorkspaceClicked:")
            try #require(workspace.target === bar && workspace.action == selector)
            _ = bar.perform(selector, with: workspace)
        }
        #expect(tags == ["A", "B"])
        let empty = try #require(rows[11].submenu?.items.first)
        #expect(empty.title == "(no windows)" && !empty.isEnabled)
        let child = try #require(rows[7].submenu?.items.first)
        #expect(child !== rows[8] && child.indentationLevel == 0 && rows[8].indentationLevel == 1)
        var focused: [UInt32] = []
        bar.onFocusWindow = { id, pid in #expect(pid == 11); focused.append(id) }
        for row in [child, rows[8]] {
            #expect(row.target === bar && row.state == .on && row.title == rows[8].title)
            let selector = NSSelectorFromString("focusWindowClicked:")
            try #require(row.action == selector)
            _ = bar.perform(selector, with: row)
        }
        #expect(focused == [.max, .max])
    }

    @Test static func menuRoutesActionsPermissionsWithoutWarningAndModeMarker() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let bar = StatusBarController()
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "|" : $0.title } }

        let wire = #"""
        {"debugOverlays":false,"ignoredWindows":[],"hiddenWorkspaces":[],
         "screens":[{"screenId":1,"workspaceTag":"1","isActive":true,"frame":{"x":0,"y":0,"w":800,"h":600},"windows":[]}]}
        """#
        let snapshot = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(wire.utf8))
        bar.snapshotProvider = { snapshot }
        bar.monitoringMinutes = { 12 }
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
        #expect(permissions.items[3].target === bar
            && permissions.items[3].action == NSSelectorFromString("openPrivacyClicked:"))
        #expect(permissions.items[4].target === bar
            && permissions.items[4].action == NSSelectorFromString("copyAuditClicked:"))

        var monitoring: [Bool] = []
        var searched = 0
        var debugToggled = 0
        bar.onSetWhatsUpMonitoring = { monitoring.append($0) }
        bar.onSearchWindows = { searched += 1 }
        bar.onToggleDebugOverlays = { debugToggled += 1 }

        for (row, name) in [(rows[1], "toggleWhatsUpMonitoring:"),
                            (rows[3], "searchWindowsClicked:"),
                            (rows[9], "toggleDebugClicked:")] {
            let selector = NSSelectorFromString(name)
            try #require(row.target === bar && row.action == selector)
            _ = bar.perform(selector, with: row)
        }
        #expect(monitoring == [false] && searched == 1 && debugToggled == 1)

        // Updating the mode marker before setup() stays a no-op without installing a status item.
        bar.updateWorkspace("1 \u{2020}")
        bar.updateWorkspace("1")
    }
}
