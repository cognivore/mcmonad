import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

@MainActor
enum DesktopCommandChecks {
    final class Receiver: Desktop {
        private(set) var commands: [DesktopCommand] = []

        func execute(_ command: DesktopCommand) { commands.append(command) }
        func screensChanged() {}
        func noteFocus() {}
        func isFocusEcho(of pid: Int32) -> Bool { false }
        func focusedWindow(_ windowId: UInt32) {}
    }

    /// Build the same dispatcher as the app, without starting Carbon, AX or a socket.
    private static func executor(_ desktop: Receiver?) -> CommandExecutor {
        CommandExecutor(
            hotkeyManager: HotkeyManager(), displayManager: DisplayManager(),
            socketServer: SocketServer(), desktop: desktop
        )
    }

    @Test static func acceptsBothLauncherSpellingsAndDefaultMode() throws {
        let receiver = Receiver()
        let full = executor(receiver)
        let minimal = executor(nil)
        for (line, expected) in [
            (#"{"cmd":"show-window-picker"}"#, "window"),
            (#"{"cmd":"show-spotlight","mode":"window"}"#, "window"),
            (#"{"cmd":"show-spotlight","mode":"new-window"}"#, "new-window"),
            (#"{"cmd":"show-spotlight","mode":"later"}"#, "later"),
            (#"{"cmd":"show-spotlight"}"#, "command"),
        ] {
            let command = try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
            let before = receiver.commands.count
            minimal.execute(command)
            #expect(receiver.commands.count == before)
            full.execute(command)
            #expect(receiver.commands.count == before + 1)
            guard case .showSpotlight(let mode) = receiver.commands.last else {
                Issue.record("A launcher request must reach the desktop as a launcher command.")
                return
            }
            #expect(mode == expected)
        }
    }

    @Test static func deliversDesktopStateInOrder() throws {
        let receiver = Receiver()
        let full = executor(receiver)
        let minimal = executor(nil)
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
        let events = receiver.commands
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
        let receiver = Receiver()
        let full = executor(receiver)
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
        #expect(receiver.commands.isEmpty)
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
