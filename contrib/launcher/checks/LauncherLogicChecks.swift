@testable import MCLauncher
import Foundation
import Testing

enum LauncherLogicChecks {
    @Test static func checkRecency() {
        let stamps: [String: UInt64] = ["b": 5, "d": 9]
        let ordered = RecentUse.order(["a", "b", "c", "d"]) { stamps[$0] ?? 0 }
        precondition(ordered == ["d", "b", "a", "c"], "\(ordered)")
        precondition(RecentUse.order([String]()) { _ in 0 } == [])
        precondition(RecentUse.window(12) == "w:12")
        precondition(RecentUse.app(bundleId: "com.x", path: "/p") == "a:com.x")
        precondition(RecentUse.app(bundleId: nil, path: "/p") == "a:/p")
    }

    // MARK: New window command

    @Test static func checkNewWindowCommand() {
        func picks(_ commands: [(String, Bool)], _ title: String?) {
            let menu = commands.map { c -> MenuCommand in
                let path = c.0.components(separatedBy: " > ")
                return MenuCommand(inside: Array(path.dropLast()), title: path.last!, isCommandN: c.1)
            }
            let got = newWindowCommand(among: menu).map { commands[$0].0 }
            precondition(got == title, "\(got ?? "nothing") instead of \(title ?? "nothing")")
        }
        // browsers: never the private one, wherever it is listed
        picks([("New Tab", false), ("New Private Window", false), ("New Window", true)], "New Window")
        picks([("New Incognito Window", false), ("New Tab", false)], nil)
        // editors: Command+N is a new file there
        picks([("New Text File", true), ("New Window", false)], "New Window")
        // Finder, Terminal, Xcode, TextEdit
        picks([("New Finder Window", true), ("New Folder", false)], "New Finder Window")
        picks([("New Window > Basic", false), ("New Window > Pro", true), ("New Tab > Pro", false)], "New Window > Pro")
        picks([("New > Tab", false), ("New > Window", false)], "New > Window")
        picks([("New", true), ("Open…", false)], "New")
        // Command+N that makes something else is not a window
        picks([("New Note", true)], nil)
        picks([("New", false)], nil)
        picks([], nil)
    }
}
