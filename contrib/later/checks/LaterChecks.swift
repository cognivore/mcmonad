@testable import MCLater
@testable import MCCapture
import MCWindowModel
// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).
//
// The protocol fixtures are what beads-mcmonad's
// `later` (1decc55) printed; the inbox checks run a stand-in `later` (a shell
// script) through the same process code the daemon uses.
import AppKit
import Foundation
import Testing

enum LaterChecks {
    static func expect(_ ok: Bool, _ what: String, file: StaticString = #file, line: UInt = #line) {
        if !ok {
            print("FAILED: \(what) (\(file):\(line))")
            exit(1)
        }
    }

    // MARK: The verb

    @Test static func checkVerb() {
        expect(LaterVerb.words(in: "later check the pangram API") == "check the pangram API", "later + words")
        expect(LaterVerb.words(in: "todo p1 split rageveil") == "p1 split rageveil", "the priority is later's to read")
        expect(LaterVerb.words(in: "Later: ask about h10n") == "ask about h10n", "dictated punctuation")
        expect(LaterVerb.words(in: "To do, call the bank") == "call the bank", "dictated 'to do'")
        expect(LaterVerb.words(in: "  later  ") == "", "the verb alone")
        expect(LaterVerb.words(in: "latergator") == nil, "a longer word is not the verb")
        expect(LaterVerb.words(in: "todoist") == nil, "an app name is not the verb")
        expect(LaterVerb.words(in: "timer 5 later") == nil, "the verb must come first")
        expect(LaterVerb.words(in: "") == nil, "empty")
    }

    // MARK: Protocol 1, as later printed it

    static let snapshotJSON = """
    {"protocol":1,"readAt":"2026-11-15T22:16:32.183032Z","unreadable":[],"beads":[
     {"id":"later-u3r","title":"check pangram API","status":"open","standing":"ready","priority":1,
      "createdAt":"2026-11-15T22:16:30Z","deferUntil":null,"labels":["app:ghostty","mcmonad","ws:3"],
      "origin":{"window":{"kind":"mac","windowId":123,"pid":456},"app":"Ghostty","title":"codex","workspace":"3",
                "screenshot":"/later/attachments/20261115-221623.png","savedAt":"2026-11-15T22:16:23.759672Z"},
      "waitsFor":[],"actions":["start","prompt","snooze","done"]},
     {"id":"later-lwp","title":"after it","status":"open","standing":"waiting","priority":2,
      "createdAt":"2026-11-15T22:16:30Z","deferUntil":null,"labels":["later"],"origin":null,"waitsFor":["later-u3r"],
      "actions":["prompt","snooze"]}]}
    """

    static let startedJSON = """
    {"protocol":1,"id":"later-u3r","prompt":"check pangram API\\n\\n(Saved for later as later-u3r on 2026-11-15 22:16 from Ghostty — “codex”. `later show later-u3r` prints everything saved with it.)","claimed":true,
     "origin":{"window":{"kind":"wayland","identifier":"toplevel-9"},"app":"foot","title":"","workspace":null,"screenshot":null,"savedAt":"2026-11-15T22:16:23Z"}}
    """

    static func snapshot() -> LaterSnapshot {
        switch Later.decode(LaterSnapshot.self, Data(snapshotJSON.utf8)) {
        case .success(let s): return s
        case .failure(let e): expect(false, "the snapshot decodes: \(e)"); fatalError()
        }
    }

    @Test static func checkProtocol() {
        let s = snapshot()
        expect(s.beads.map(\.id.rawValue) == ["later-u3r", "later-lwp"], "order is later's")
        expect(s.readyCount == 1 && s.startedCount == 0, "counts")
        expect(s.beads[0].origin?.window == .mac(windowId: 123, pid: 456), "mac window")
        expect(s.beads[0].origin?.screenshot == "/later/attachments/20261115-221623.png", "screenshot path")
        expect(s.beads[1].waitsFor == [BeadID(rawValue: "later-u3r")] && s.beads[1].standing == .waiting, "waits for")
        expect(s.beads[0].origin?.savedAt == Date.iso("2026-11-15T22:16:23.759672Z"), "fractional seconds")

        if case .success(let st) = Later.decode(LaterStarted.self, Data(startedJSON.utf8)) {
            expect(st.claimed && st.origin?.window == .wayland(identifier: "toplevel-9"), "started, from Linux")
        } else { expect(false, "started decodes") }

        let v2 = snapshotJSON.replacingOccurrences(of: "\"protocol\":1", with: "\"protocol\":2")
        if case .failure(let e) = Later.decode(LaterSnapshot.self, Data(v2.utf8)) {
            expect(e.description.contains("protocol 2"), "another version says which: \(e)")
        } else { expect(false, "protocol 2 must be refused") }
        if case .failure(let e) = Later.decode(LaterSnapshot.self, Data("later: no".utf8)) {
            expect(e.description.contains("LaterSnapshot") && !e.description.contains("later: no"), "identify the reply without quoting it")
        } else { expect(false, "garbage must be refused") }
        let oddStanding = snapshotJSON.replacingOccurrences(of: "\"standing\":\"ready\"", with: "\"standing\":\"maybe\"")
        if case .success = Later.decode(LaterSnapshot.self, Data(oddStanding.utf8)) {
            expect(false, "a standing protocol 1 does not have is refused")
        }
    }

    @Test static func repliesRequireTheirOwnVersion() {
        let saved = Data(#"{"protocol":2,"id":"later-x","title":"unused"}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(LaterSaved.self, from: saved) }
        guard case .failure(let wrongVersion) = Later.decode(LaterSnapshot.self, Data(#"{"protocol":3}"#.utf8)) else {
            Issue.record("A future snapshot must fail before interpreting its body")
            return
        }
        #expect(wrongVersion.description.contains("protocol 3"))
        let data = Data(#"{"protocol":1,"id":"secret-id","prompt":"confidential","claimed":7}"#.utf8)
        guard case .failure(let why) = Later.decode(LaterStarted.self, data) else {
            Issue.record("Claimed must be a Boolean")
            return
        }
        #expect(why.description.contains("claimed"))
        #expect(!why.description.contains("secret-id"))
        #expect(!why.description.contains("confidential"))
    }

    @Test static func beadReferencesArePlainStrings() throws {
        for text in ["", "later-19", "🔑 \\ with\nspacing"] {
            let bytes = try JSONEncoder().encode(text)
            let id = try JSONDecoder().decode(BeadID.self, from: bytes)
            #expect(id.description == text)
            #expect(try JSONEncoder().encode(id) == bytes)
        }
        let record = Data(#"{"rawValue":"later-19"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(BeadID.self, from: record) }
    }

    @Test static func checkRequest() throws {
        let source = LaterSource(window: .mac(windowId: 42, pid: 7), app: "Ghostty", title: "codex", workspace: nil)
        let data = try Later.encode(LaterSaveRequest(words: "p1 note", source: source, screenshot: "/tmp/x.png", text: nil, missing: ["No text."]))
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        expect(json["protocol"] as? Int == 1 && json["words"] as? String == "p1 note", "version and words")
        let window = ((json["source"] as? [String: Any])?["window"] as? [String: Any]) ?? [:]
        expect(window["kind"] as? String == "mac" && window["windowId"] as? Int == 42 && window["pid"] as? Int == 7, "mac window: \(window)")
        expect(json["text"] == nil && (json["source"] as? [String: Any])?["workspace"] == nil, "absent stays absent")
        expect(json["screenshot"] as? String == "/tmp/x.png" && json["missing"] as? [String] == ["No text."], "capture")
    }

    // MARK: Rows

    @Test static func checkRows() {
        let s = snapshot()
        let now = Date.iso("2026-11-15T23:00:00Z") ?? Date()
        let rows = Later.beadRows(s, now: now)
        expect(rows.count == 2 && rows[0].title == "◆ check pangram API" && rows[1].title == "◇ after it", "marks")
        expect(rows[0].detail?.contains("later-u3r · P1 · ready · Ghostty — codex · ws 3") == true, "detail: \(rows[0].detail ?? "")")
        expect(rows[1].detail?.contains("blocked") == true, "waiting on another bead is blocked")
        expect(rows[0].haystack.contains("pangram") && rows[0].haystack.contains("ghostty"), "searchable")

        let a = Later.actionRows(s.beads[0], originAlive: true)
        let ready = s.beads[0].id
        expect(a.map(\.action) == [.start(ready), .copyPrompt(ready), .openScreenshot(ready), .change(.snooze, ready), .change(.done, ready)],
               "the ready bead's actions, as later allows them")
        expect(a.first?.title.hasPrefix("Start: copy the prompt, and go back to codex") == true, "start, window alive")
        let gone = Later.actionRows(s.beads[0], originAlive: false)
        expect(gone.first?.title.contains("workspace 3") == true, "window gone: its workspace")
        let blocked = s.beads[1].id
        let b = Later.actionRows(s.beads[1], originAlive: false)
        expect(b.map(\.action) == [.copyPrompt(blocked), .change(.snooze, blocked)], "a blocked bead is neither started nor closed")
        let woken = LaterBead(id: blocked, title: "t", status: "deferred", standing: .waiting, priority: 2, createdAt: Date(),
                              deferUntil: nil, labels: [], origin: nil, waitsFor: [], actions: ["wake", "prompt", "done", "teleport"])
        expect(Later.actionRows(woken, originAlive: false).map(\.action) == [.change(.wake, blocked), .copyPrompt(blocked), .change(.done, blocked)],
               "a snoozed bead is woken; an action this launcher does not know is left out")
        let started = LaterBead(id: ready, title: "in flight", status: "in_progress", standing: .started, priority: 1,
                                createdAt: now, deferUntil: nil, labels: [], origin: nil, waitsFor: [],
                                actions: ["start", "putBack"])
        expect(Later.beadRow(started, now: now).title == "▸ in flight", "started bead mark")
        let startedActions = Later.actionRows(started, originAlive: false)
        expect(startedActions.map(\.action) == [.start(ready), .change(.putBack, ready)], "started bead actions")
        expect(startedActions.first?.title == "Continue: copy the prompt", "started bead uses Continue")

        let src = LaterSource(window: .mac(windowId: 1, pid: 1), app: "Ghostty", title: "codex", workspace: "3")
        expect(Later.saveRow(words: "x", source: src, snapshot: s).title == "Save for later: “x” — with Ghostty — codex", "save with window")
        let noteOnly = Later.saveRow(words: "x", source: nil, snapshot: s)
        expect(noteOnly.title == "Save for later: “x”" && noteOnly.detail == "no window was focused: the note alone is saved",
               "save without window")
        expect(Later.saveRow(words: "", source: src, snapshot: s).action == .save(""), "save the window itself")
        expect(Later.saveRow(words: "", source: nil, snapshot: s).action == .browse, "nothing to save: browse")
        expect(Later.viewRow.action == .openView && Later.viewRow.haystack.contains("graph"), "the page is findable as a graph")
    }

    @Test static func checkScale() {
        let displays = [CaptureGeometry.Display(bounds: CGRect(x: 0, y: 0, width: 3440, height: 1440), scale: 1),
                        CaptureGeometry.Display(bounds: CGRect(x: -1728, y: 300, width: 1728, height: 1117), scale: 2)]
        expect(CaptureGeometry.scale(for: CGRect(x: 0, y: 30, width: 3440, height: 1410), displays: displays) == 1, "a window on the 1× display")
        expect(CaptureGeometry.scale(for: CGRect(x: -1700, y: 400, width: 800, height: 600), displays: displays) == 2, "a window on the 2× display")
        expect(CaptureGeometry.scale(for: CGRect(x: -200, y: 400, width: 1000, height: 600), displays: displays) == 1, "most of it decides")
        expect(CaptureGeometry.scale(for: CGRect(x: -1727, y: 1416, width: 900, height: 700), displays: displays) == 2, "a parked window")
        let crossing = CGRect(x: -200, y: 400, width: 400, height: 200)
        expect(CaptureGeometry.scale(for: crossing, displays: displays) == 1, "an equal split keeps display priority")
        expect(CaptureGeometry.scale(for: crossing, displays: displays.reversed()) == 2, "the first display wins the tie")
        expect(CaptureGeometry.scale(for: .zero, displays: displays.reversed()) == 1, "no area means no winner")
        expect(CaptureGeometry.scale(for: CGRect(x: 9000, y: 9000, width: 10, height: 10), displays: displays) == 1, "on no display: 1×")
    }

    // MARK: `later`, through the real process code

    static func standIn() -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("later-checks-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("later").path
        let snapshot = snapshotJSON.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "'", with: "")
        let script = """
        #!/bin/sh
        # Stand-in for later: answers by command, keeps what it was sent.
        printf '%s\\n' "$@" > "$0.$1.args"
        case "$1" in
          snapshot) printf '%s' '\(snapshot)' ;;
          save)     cat > "$0.save.stdin"; printf '%s' '{"protocol":1,"id":"later-new","title":"t"}' ;;
          prompt)   printf 'the prompt\\n' ;;
          done)     echo "later: bd close failed with status 1: no issue found matching $2" >&2; exit 1 ;;
          snooze)   sleep 5 ;;
          start)    printf '%s' '{"protocol":2,"id":"x","prompt":"","claimed":false,"origin":null}' ;;
        esac
        """
        FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        return path
    }

    @Test static func checkInbox() async {
        let cli = standIn()
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: cli).deletingLastPathComponent()) }
        let inbox = LaterInbox(cli: cli, deadline: 1)

        guard case .success(let s) = await inbox.snapshot() else { expect(false, "snapshot"); return }
        expect(s.beads.count == 2, "snapshot through a process")

        let source = LaterSource(window: .mac(windowId: 42, pid: 7), app: "Ghostty", title: "codex", workspace: "3")
        guard case .success(let saved) = await inbox.save(LaterSaveRequest(words: "p1 note", source: source, screenshot: nil, text: "x", missing: [])) else {
            expect(false, "save"); return
        }
        expect(saved.id == BeadID(rawValue: "later-new"), "saved id")
        let sent = (try? String(contentsOfFile: cli + ".save.stdin", encoding: .utf8)) ?? ""
        expect(sent.contains("\"words\":\"p1 note\"") && sent.contains("\"kind\":\"mac\""), "the request goes in on stdin: \(sent)")

        expect(await inbox.prompt(BeadID(rawValue: "later-u3r")) == .success("the prompt"), "prompt as text")
        let args = (try? String(contentsOfFile: cli + ".prompt.args", encoding: .utf8)) ?? ""
        expect(args == "prompt\nlater-u3r\n", "prompt arguments: \(args)")

        if case .failure(.exited(let verb, let status, let err)) = await inbox.change(.done, BeadID(rawValue: "later-x")) {
            expect(verb == "done" && status == .exited(1) && err == "bd close failed with status 1: no issue found matching later-x", "stderr kept, prefix dropped: \(err)")
        } else { expect(false, "a non-zero exit is a fault") }

        let t0 = Date()
        if case .failure(.timedOut(_, let secs)) = await inbox.change(.snooze, BeadID(rawValue: "later-x")) {
            expect(secs == 1 && Date().timeIntervalSince(t0) < 4, "stopped at the deadline")
        } else { expect(false, "a hung call times out") }

        if case .failure(.malformed(let verb, let why)) = await inbox.start(BeadID(rawValue: "later-x")) {
            expect(verb == "start" && why.description.contains("protocol 2"), "a later of another protocol is refused")
        } else { expect(false, "protocol 2 from later must be refused") }

        if case .failure(.missing(let path)) = await LaterInbox(cli: "/nonexistent/later").snapshot() {
            expect(path == "/nonexistent/later", "a missing later says which path")
        } else { expect(false, "a missing later is a fault") }
    }

    private struct Desktop: DesktopActions {
        var snapshot: OverlaySnapshot? { nil }
        func focus(_ id: UInt32, _ pid: Int32) { Issue.record("Unexpected focus") }
        func view(_ tag: String) { Issue.record("Unexpected workspace switch") }
    }

    @MainActor
    @Test static func refreshCannotReportAFailedChangeAsSuccessful() async throws {
        let path = standIn()
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
        var changes = 0
        let controller = LaterController(cli: path, desktop: Desktop()) { if $0 == .changed { changes += 1 } }
        func waitForRefresh(after count: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while changes <= count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(changes > count)
        }
        let id = BeadID(rawValue: "later-x")
        controller.change(.done, id)
        try await waitForRefresh(after: 0)
        #expect(controller.snapshot?.beads.count == 2)
        #expect(controller.problem?.contains("bd close failed") == true)
        let count = changes
        controller.refresh()
        try await waitForRefresh(after: count)
        #expect(controller.problem?.contains("bd close failed") == true)

        let beforeSave = changes
        controller.save(words: "a note without a window", source: nil)
        try await waitForRefresh(after: beforeSave)
        #expect(controller.problem == nil)
        let sent = try String(contentsOfFile: path + ".save.stdin", encoding: .utf8)
        #expect(sent.contains("a note without a window") && !sent.contains("screenshot"))
    }

    @MainActor
    @Test static func checkMenu() throws {
        _ = NSApplication.shared
        // Detached menu with cli: nil — never installs a status item or starts a timer.
        var events: [LaterController.Event] = []
        let desktop = Desktop()
        let controller = LaterController(cli: nil, desktop: desktop) { events.append($0) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "|" : $0.title } }

        controller.menuWillOpen(menu)
        #expect(titles(menu) == [
            "Later — reading the inbox…", "|",
            "Open the graph, with screenshots…", "Browse in the launcher", "Save the focused window for later…",
        ])
        #expect(!menu.items[0].isEnabled && menu.items[0].action == nil)
        #expect(events.isEmpty)

        let now = try #require(Date.iso("2026-11-15T23:00:00Z"))
        let fault = LaterFault.missing(cli: "/no/later")
        controller.rebuild(menu, snapshot: snapshot(), fault: fault, now: now)
        let rows = menu.items
        try #require(rows.count == 9)
        #expect(rows[0].title == "Later — 1 ready · 0 started · 1 waiting" && !rows[0].isEnabled)
        #expect(rows[1].title.hasPrefix("◆ check pangram API"))
        #expect(rows[2].isSeparatorItem)
        #expect(rows[3].title.hasPrefix("⚠ ") && !rows[3].isEnabled)
        #expect(rows[4].title == "Copy the error" && rows[4].target != nil && rows[4].action != nil)
        #expect(rows[5].isSeparatorItem)
        #expect(rows[6].title == "Open the graph, with screenshots…" && rows[6].target != nil
                && rows[6].action != nil)

        for index in [1, 7, 8] {
            try #require(rows[index].target != nil && rows[index].isEnabled && rows[index].action != nil)
            menu.performActionForItem(at: index)
        }
        let target = try #require(rows[1].target as? NSObject)
        let selector = try #require(rows[1].action)
        rows[1].representedObject = 42
        _ = target.perform(selector, with: rows[1])
        #expect(events == [.openLauncher(BeadID(rawValue: "later-u3r")), .openLauncher(nil), .openCommand("later ")])

        weak var released: LaterController?
        autoreleasepool {
            let detached = NSMenu()
            let transient = LaterController(cli: nil, desktop: desktop) { _ in }
            transient.rebuild(detached, snapshot: nil, fault: nil, now: now)
            released = transient
        }
        #expect(released == nil)
    }
}
