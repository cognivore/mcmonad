@testable import MCLauncher
import Foundation
import MCWindowModel
import Testing

@MainActor
enum LauncherCatalogChecks {
    @Test static func timerGrammar() throws {
        #expect(TimerCommand("timerx 5") == nil)
        for text in ["timer", "TiMer: 0", "timer -1", "timer 1441", "timer 2seconds"] {
            #expect(TimerCommand(text) == .prompt)
        }
        for token in ["15", "15m", "15min", "15mins", "15minute", "15minutes", "Fifteen"] {
            let field = "Check\t\(token) Build 2"
            let countdown = try #require(Countdown(field))
            #expect(countdown.seconds == 900)
            #expect(countdown.label == "Check Build 2")
            #expect(TimerCommand("TiMer: " + field) == .start(countdown))
            #expect(LauncherRow.timer(.start(countdown)).title == "Start 15-minutes timer — Check Build 2")
        }
        #expect(!LauncherRow.countdown("").activatable)
        #expect(!LauncherRow.countdown("1441").activatable)
        guard case .timer(.start(let valid)) = LauncherRow.countdown(" five stretch ").action else {
            Issue.record("A spoken countdown must be selectable in the prompt")
            return
        }
        #expect(valid.minutes == 5 && valid.label == "stretch")
        #expect(Countdown("an")?.minutes == 1)
        #expect(Countdown("1440")?.seconds == 86_400)
        #expect(Countdown("0 30 60")?.label == "0 60")
        #expect(Countdown("999999999999999999999999999") == nil)
    }

    @Test static func displayRoleLabelsHandleOutOfRangeDimensions() throws {
        let frame = CGRect(x: 0, y: 0, width: 1e30, height: 800.75)
        let display = AttachedDisplay(uuid: "test", name: "Wide", frame: frame, isMain: false)
        let rows = LauncherCatalog(apps: { [] }, displays: [(display, .primary)], snapshot: nil, summariesEnabled: false).commands
        let first = try #require(rows.first { $0.title.hasPrefix("Screen Wide ") })
        #expect(first.title.contains("(?×800, now "))
    }

    @Test static func discoveryFollowsAliasesAndRereadsReplacedBundles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("AppIndex-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let system = root.appendingPathComponent("System")
        let store = root.appendingPathComponent("Store")
        let utilities = system.appendingPathComponent("Utilities")
        let tool = home.appendingPathComponent("Tool.app")

        func install(_ app: URL, _ id: String) throws {
            let contents = app.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": "test.fallback", "CFBundleIdentifier-macos": id,
                                   "CFBundlePackageType": "APPL"],
                format: .xml, options: 0
            )
            try data.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
        }
        try install(tool, "test.first")
        try install(tool.appendingPathComponent("Helper.app"), "test.embedded")
        try install(home.appendingPathComponent("Group/Other/TooDeep.app"), "test.deep")
        try install(system.appendingPathComponent("Tool.app"), "test.shadowed")
        try install(utilities.appendingPathComponent("Tools/Worker.app"), "test.worker")
        try install(store.appendingPathComponent("Nix.app"), "test.link")
        try fm.createSymbolicLink(at: home.appendingPathComponent("Nix Apps"), withDestinationURL: store)
        try fm.createSymbolicLink(at: system.appendingPathComponent("Other.app"), withDestinationURL: tool)
        try fm.createSymbolicLink(at: system.appendingPathComponent("Gone.app"),
                                  withDestinationURL: root.appendingPathComponent("Missing.app"))

        let index = AppIndex(roots: [home.path, system.path, utilities.path])
        let start = ContinuousClock.now
        let first = index.applications(at: start)
        #expect(first.count == 3)
        #expect(first.compactMap(\.bundleId).sorted() == ["test.first", "test.link", "test.worker"])
        #expect(first.first { $0.bundleId == "test.first" }?.url.path == tool.path)

        try install(tool, "test.replaced")
        let warm = index.applications(at: start.advanced(by: .seconds(59)))
        #expect(warm.compactMap(\.bundleId) == first.compactMap(\.bundleId))
        let rebuilt = index.applications(at: start.advanced(by: .seconds(60)))
        #expect(rebuilt.compactMap(\.bundleId).sorted() == ["test.link", "test.replaced", "test.worker"])
        #expect(rebuilt.contains { $0.haystack.contains("test.replaced") })
    }

    @Test static func commandCatalog() throws {
        func app(_ name: String, _ bundleId: String) -> AppIndex.AppEntry {
            .init(name: name, url: URL(fileURLWithPath: "/\(name).app"), bundleId: bundleId, haystack: name.lowercased())
        }
        let display = AttachedDisplay(uuid: "test", name: "Display", frame: .zero, isMain: true)
        let catalog = LauncherCatalog(
            apps: { [app("Acorn", "test.acorn"), app("Screenshot", "com.apple.screenshot.launcher")] },
            displays: [(display, .primary)], snapshot: nil, summariesEnabled: false
        )
        let recent = RecentUse()
        func matches(_ raw: String) -> [LauncherRow] {
            let query = LauncherQuery(raw, summariesEnabled: false)
            let other = query.commands(in: catalog, saved: [], recent: recent)
            return query.suggestions(in: nil) + other
        }
        let ordinary = try #require(matches("Acorn").first)
        let bang = try #require(matches("  !  acorn  ").first)
        guard case .launchApp(let first) = ordinary.action, case .newWindow(let second) = bang.action else {
            Issue.record("A bang must change the app action to opening another window")
            return
        }
        #expect(first.url == second.url)
        #expect(ordinary.recentKey == bang.recentKey)
        #expect(matches("timer").map(\.recentKey).filter { $0 == RecentUse.timer }.count == 1)
        #expect(matches("screenshot").count == 1)
        #expect(matches("what's up").count == 1)
        let roles = matches("screen").compactMap { row -> ScreenRole? in
            guard case .setScreenRole(let id, let role) = row.action, id == "test" else { return nil }
            return role
        }
        #expect(roles == ScreenRole.allCases.filter { $0 != .primary })
        guard case .whereIs(let question, true)? = matches("! where is Draft?").first?.action,
              case .whatsUp(true)? = matches("!sup").first?.action,
              case .screenshot(.delayed(3))? = matches("3 scr").first?.action else {
            Issue.record("Built-in commands must preserve their force flags and delay")
            return
        }
        #expect(question.question == "Draft")
    }

    @Test static func windowsRankTitlesBeforeText() throws {
        let json = """
        {"debugOverlays":false,"ignoredWindows":[],
         "screens":[{"screenId":1,"workspaceTag":"A","isActive":true,"frame":{"x":0,"y":0,"w":100,"h":100},
         "windows":[{"windowId":1,"pid":10,"appName":"Notes","frame":{"x":0,"y":0,"w":20,"h":20}}]}],
         "hiddenWorkspaces":[{"tag":"B","windows":[
         {"windowId":2,"pid":20,"title":"Draft","frame":{"x":0,"y":0,"w":20,"h":20}},
         {"windowId":3,"pid":30,"title":"Draft","frame":{"x":0,"y":0,"w":20,"h":20}}]}]}
        """
        let snapshot = try JSONDecoder().decode(OverlaySnapshot.self, from: Data(json.utf8))
        var scans = 0
        let catalog = LauncherCatalog(
            apps: { scans += 1; return [] }, displays: [], snapshot: snapshot, summariesEnabled: false
        )
        let rows = catalog.windows
        #expect(scans == 0)
        let titles = catalog.commands.map(\.title)
        #expect(!titles.isEmpty)
        #expect(catalog.commands.map(\.title) == titles)
        #expect(scans == 1)
        #expect(rows.map(\.title) == ["Notes   ·  A", "? — Draft   ·  B", "? — Draft   ·  B"])
        let recent = RecentUse()
        let query = LauncherQuery("Draft", summariesEnabled: false)
        #expect(query.ranked(rows, recent: recent).map(\.recentKey) == ["w:2", "w:3"])
        recent.touch(RecentUse.window(3))
        recent.touch(RecentUse.window(1))
        var reads: [UInt32] = []
        func text(_ id: UInt32) -> (String, String)? {
            reads.append(id)
            let sample = "line one\n📄 DRAFT sent\nline three"
            return (sample, sample.lowercased())
        }
        let empty = LauncherQuery("", summariesEnabled: false)
        #expect(empty.ranked(rows, recent: recent, evidence: text).map(\.recentKey) == ["w:1", "w:3", "w:2"])
        let noise = LauncherQuery("the my of", summariesEnabled: false)
        #expect(noise.ranked(rows, recent: recent, evidence: text).isEmpty)
        #expect(reads.isEmpty)
        let matches = query.ranked(rows, recent: recent, evidence: text)
        #expect(matches.map(\.recentKey) == ["w:3", "w:2", "w:1"])
        #expect(reads == [1])
        #expect(matches.last?.detail == .init("📄 DRAFT sent", ranges: [NSRange(location: 3, length: 5)]))
        #expect(rows.allSatisfy { $0.detail == nil })
        let missing = LauncherQuery("Draft missing", summariesEnabled: false)
        #expect(missing.ranked(rows, recent: recent, evidence: text).isEmpty)
    }

    @Test static func awakeUpdatesUseTheCurrentParsedLength() {
        for input in [LauncherQuery.Input.field, .speech] {
            for mode in LauncherMode.allCases {
                var requests: [String] = []
                var ready: String?
                func suggestions(_ text: String, after change: LauncherChange?) -> [LauncherRow]? {
                    let query = LauncherQuery.filter(.init(mode, text, input: input), after: change,
                                                     summariesEnabled: false, selectionMoved: true)
                    return query?.suggestions(in: nil) { length in
                        requests.append(length)
                        guard ready == length else { return [.hint("Checking")] }
                        return [LauncherRow(title: "Ready", action: .startAwake(length: length))]
                    }
                }
                let text = "  !  Awake:  30  "
                #expect(suggestions(text, after: nil)?.first?.activatable == false)
                ready = "30"
                guard case .startAwake("30")? = suggestions(text, after: .awake)?.first?.action else {
                    Issue.record("The preview reply should replace the pending hint in every mode")
                    return
                }
                #expect(suggestions("! awake 2h", after: .awake)?.first?.activatable == false)
                #expect(suggestions("! Notes", after: .awake) == nil)
                #expect(requests == ["30", "30", "2h"])
            }
        }
    }

    @Test static func backgroundChangesSkipUnrelatedSearches() {
        var parses = 0
        func summaries() -> Bool {
            parses += 1
            return false
        }
        func updates(_ text: String, in mode: LauncherMode, after change: LauncherChange,
                     moved: Bool = false) -> Bool {
            LauncherQuery.filter(.init(mode, text), after: change, summariesEnabled: summaries(), selectionMoved: moved) != nil
        }
        #expect(!updates("! Draft", in: .window, after: .index, moved: true))
        #expect(!updates("! Draft", in: .command, after: .index))
        #expect(!updates("! Draft", in: .window, after: .summaries))
        #expect(parses == 0)
        for raw in ["", "  ", "!", "  !  "] {
            #expect(!updates(raw, in: .window, after: .index))
            #expect(!updates(raw, in: .command, after: .later))
            #expect(updates(raw, in: .later, after: .later))
        }
        #expect(updates("! Draft", in: .window, after: .index))
        #expect(!updates("! Draft", in: .window, after: .later))
        #expect(updates("! Draft", in: .command, after: .later, moved: true))
    }

    @Test static func selectionSkipsHints() {
        let row = LauncherRow.timer(.prompt)
        let selection = LauncherSelection(rows: [.hint("header"), row, .hint("divider"), row, .hint("footer")])
        #expect(selection.preferred() == 1)
        #expect(selection.preferred(keeping: 3) == 3)
        #expect(selection.preferred(keeping: 4) == 1)
        #expect(selection.move(from: 1, .up) == 1)
        #expect(selection.move(from: 1, .down) == 3)
        #expect(selection.move(from: 3, .down) == 3)
        #expect(selection.move(from: 3, .up) == 1)
        #expect(LauncherSelection(rows: [.hint("loading")]).move(from: 0, .down) == nil)
        #expect(LauncherSelection(rows: []).preferred(keeping: 1) == nil)
    }
}
