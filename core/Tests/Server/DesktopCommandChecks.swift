import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

@MainActor
enum DesktopCommandChecks {
    /// Build the same dispatcher as the app, without starting Carbon, AX or a socket.
    private static func recording(_ record: @escaping @MainActor (DesktopCommand) -> Void) -> WindowServer {
        WindowServer { _ in
            Desktop(isFocusEcho: { _ in false }) {
                if case .command(let command) = $0 { record(command) }
            }
        }
    }

    @Test static func acceptsBothLauncherSpellingsAndDefaultMode() throws {
        var commands: [DesktopCommand] = []
        let full = recording { commands.append($0) }
        let minimal = WindowServer { _ in nil }
        for (line, expected) in [
            (#"{"cmd":"show-window-picker"}"#, "window"),
            (#"{"cmd":"show-spotlight","mode":"window"}"#, "window"),
            (#"{"cmd":"show-spotlight","mode":"new-window"}"#, "new-window"),
            (#"{"cmd":"show-spotlight","mode":"later"}"#, "later"),
            (#"{"cmd":"show-spotlight"}"#, "command"),
        ] {
            let command = try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
            let before = commands.count
            minimal.execute(command)
            #expect(commands.count == before)
            full.execute(command)
            #expect(commands.count == before + 1)
            guard case .showSpotlight(let mode) = commands.last else {
                Issue.record("A launcher request must reach the desktop as a launcher command.")
                return
            }
            #expect(mode == expected)
        }
    }

    @Test static func deliversDesktopStateInOrder() throws {
        var events: [DesktopCommand] = []
        let full = recording { events.append($0) }
        let minimal = WindowServer { _ in nil }
        let lines = [
            #"{"cmd":"set-workspace-indicator","tag":"3"}"#,
            #"{"cmd":"set-overlay-state","snapshot":{"debugOverlays":false,"screens":[],"hiddenWorkspaces":[],"ignoredWindows":[]}}"#,
            #"{"cmd":"set-debug-overlays","on":true}"#,
            #"{"cmd":"set-timers","timers":[{"id":5,"label":"tea","fireAt":6.25,"workspace":"3"}]}"#,
            #"{"cmd":"set-ocr-index","on":false}"#,
            #"{"cmd":"set-link-browsers","bundleIds":["com.example.browser"]}"#,
            #"{"cmd":"open-link","id":7,"windowId":12,"pid":34,"quiet":true,"from":"3","workspace":"4"}"#,
            #"{"cmd":"open-link","id":8,"quiet":false}"#,
            #"{"cmd":"ignored-attribution-reply","screenFrame":{"x":-200,"y":0,"w":200,"h":400},"windowIds":[42]}"#,
            #"{"cmd":"workspace-reply","id":"00000000-0000-0000-0000-000000000007","reply":"{}","from":null,"workspace":"o8"}"#,
        ]
        for line in lines {
            let command = try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
            minimal.execute(command)
            full.execute(command)
        }
        try #require(events.count == lines.count)
        guard case .setWorkspaceIndicator("3") = events[0],
              case .setOverlayState(let snapshot) = events[1],
              case .setDebugOverlays(true) = events[2],
              case .setTimers(let timers) = events[3],
              case .setOcrIndex(false) = events[4],
              case .setLinkBrowsers(let browsers) = events[5],
              case .openLink(7, let target?, true, "3", "4") = events[6],
              case .openLink(8, nil, false, nil, nil) = events[7],
              case .ignoredAttributionReply(let frame, let ids) = events[8],
              case .workspaceReply(let id, "{}", nil, "o8") = events[9]
        else {
            Issue.record("The desktop must receive every supported command once and in the order sent.")
            return
        }

        #expect(snapshot.screens.isEmpty && snapshot.ignoredWindows.isEmpty)
        #expect(timers.map(\.id) == [5])
        #expect(timers.first?.durationSec == nil)
        #expect(browsers == ["com.example.browser"])
        #expect(target.windowId == 12 && target.pid == 34)
        #expect(frame == CGRect(x: -200, y: 0, width: 200, height: 400))
        #expect(ids == [42])
        #expect(id.uuidString == "00000000-0000-0000-0000-000000000007")
    }

    @Test static func rejectsIncompleteCommandsBeforeDispatch() {
        var commands: [DesktopCommand] = []
        let full = recording { commands.append($0) }
        for line in [
            #"{"cmd":"set-overlay-state","snapshot":{"debugOverlays":false,"screens":[],"hiddenWorkspaces":[]}}"#,
            #"{"cmd":"set-ocr-index","on":"true"}"#,
            #"{"cmd":"open-link","id":7,"windowId":12,"quiet":true}"#,
            #"{"cmd":"workspace-reply","id":"not-a-uuid","reply":"{}"}"#,
            #"{"cmd":"workspace-reply","id":"00000000-0000-0000-0000-000000000007"}"#,
            #"{"cmd":"some-unknown-action"}"#,
        ] {
            #expect(throws: DecodingError.self) {
                full.execute(try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8)))
            }
        }
        #expect(commands.isEmpty)
    }

    @Test static func hookObservesWorkspaceFocusEchoesAndReleasesServer() {
        var observed = 0
        var checked: [Int32] = []
        var retainedServices: WindowServices?
        weak var released: WindowServer?
        let first: Int32 = getpid() == 42 ? 44 : 42
        let second = first + 1
        autoreleasepool {
            let server = WindowServer { services in
                retainedServices = services
                return Desktop(isFocusEcho: { pid in
                    _ = services
                    checked.append(pid)
                    return true
                }) { event in
                    if case .focusObserved = event { observed += 1 }
                }
            }
            released = server
            server.activated(getpid(), via: .workspace)
            #expect(observed == 0 && checked.isEmpty)
            server.activated(first, via: .skyLight)
            #expect(observed == 0 && checked == [first])
            server.activated(second, via: .workspace)
            #expect(observed == 1 && checked == [first, second])
        }
        #expect(released == nil)
        #expect(retainedServices?.displays().isEmpty == true)
    }

    @Test static func hotkeyListComesOnlyFromTheConfig() throws {
        for keys in ["[]", #"[{"id":3,"keyCode":35,"modifiers":2048}]"#] {
            let line = #"{"cmd":"register-hotkeys","hotkeys":\#(keys)}"#
            let command = try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
            guard case .registerHotkeys(let specs) = command else {
                Issue.record("Custom hotkeys belong to the window server even when the launcher is absent.")
                return
            }
            if keys == "[]" {
                #expect(specs.isEmpty)
            } else {
                #expect(specs.map(\.id) == [3])
                #expect(specs.first?.keyCode == 35 && specs.first?.modifiers == 2048)
            }
        }
    }
}
