@testable import MCLauncher
import Foundation
import Testing

enum LauncherLogicChecks {
    @MainActor @Test static func checkRecency() {
        let recent = RecentUse()
        recent.touch("b")
        recent.touch("d")
        let rows = ["a", "b", "c", "d"].map { LauncherRow(title: $0, action: .hint, haystack: "some", recentKey: $0) }
        for raw in ["", "  ", "!", "some", "!some"] {
            let query = LauncherQuery(raw, summariesEnabled: false)
            #expect(query.ranked(rows, recent: recent).map(\.title) == ["d", "b", "a", "c"])
            #expect(query.ranked([], recent: recent).isEmpty)
        }
        #expect(RecentUse.window(12) == "w:12")
        #expect(RecentUse.app(bundleId: "com.x", path: "/p") == "a:com.x")
        #expect(RecentUse.app(bundleId: nil, path: "/p") == "a:/p")
    }

    // MARK: New window command

    @Test static func checkNewWindowCommand() {
        func picks(_ commands: [(String, Bool)], _ title: String?) {
            var choice = NewWindowCommand<String>()
            for (name, shortcut) in commands {
                let path = name.components(separatedBy: " > ")
                choice.consider(name, title: path.last!, parent: path.dropLast().first, commandN: shortcut)
            }
            let got = choice.selection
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
        picks([("New", true), ("New Finder Window", false), ("New Window > Basic", true)], "New Window > Basic")
        picks([("New Window > Basic", true), ("New > Window", false), ("New Window", false)], "New Window")
        picks([("New InPrivate Window", true), ("New Guest Window", true), ("New Tor Window", true)], nil)
        picks([("New Document...", true), ("NEW > WINDOW…", false)], "NEW > WINDOW…")
        var same = NewWindowCommand<Int>()
        var reads = 0
        func shortcut() -> Bool { reads += 1; return true }
        for item in [17, 21] {
            same.consider(item, title: "New Window", parent: nil, commandN: shortcut())
        }
        same.consider(1, title: "Open File", parent: nil, commandN: shortcut())
        #expect(same.selection == 17)
        #expect(reads == 0)
    }
}
