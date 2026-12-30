import Foundation
import MCWindowModel
import Testing

enum WindowCommandChecks {
    static func decode(_ line: String) throws -> IPCCommand {
        try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
    }

    @Test static func announceWindowIdentityProtocol() throws {
        struct Greeting: Decodable {
            let event: String
            let protocolVersion: Int
        }
        let bytes = try JSONEncoder().encode(IPCEvent.ready)
        let greeting = try JSONDecoder().decode(Greeting.self, from: bytes)
        #expect(greeting.event == "ready")
        #expect(greeting.protocolVersion == 22)
    }

    @Test static func focusQueriesRequireANonzeroUnsignedID() throws {
        for suffix in [
            "", #","id":null"#, #","id":0"#, #","id":-1"#, #","id":1.5"#,
            #","id":"1""#, #","id":true"#, #","id":18446744073709551616"#,
        ] {
            #expect(throws: DecodingError.self) {
                try decode(#"{"cmd":"query-focused-window"\#(suffix)}"#)
            }
        }
    }

    @Test static func neverExpandAnIncompleteVisibilityRequest() throws {
        for verb in ["hide-windows", "show-windows"] {
            for fields in [
                #""windowIds":[7]"#, #""windows":[{"windowId":7}]"#,
                #""windows":[{"windowId":7,"pid":11},{"windowId":7,"pid":12}]"#,
                #""windows":[{"windowId":7,"pid":0}]"#
            ] {
                #expect(throws: DecodingError.self) {
                    try decode(#"{"cmd":"\#(verb)",\#(fields)}"#)
                }
            }
        }
        guard case .showWindows(let ordered) = try decode(
            #"{"cmd":"show-windows","windows":[{"windowId":7,"pid":11},{"windowId":4,"pid":11}]}"#
        ), case .hideWindows(let none) = try decode(#"{"cmd":"hide-windows","windows":[]}"#)
        else { Issue.record("Valid visibility requests must preserve their targets."); return }
        #expect(ordered.map(\.windowId) == [7, 4])
        #expect(ordered.map(\.pid) == [11, 11])
        #expect(none.isEmpty)
    }

    @Test static func acceptsOnlyCompleteWindowTargets() throws {
        guard case .focusWindow(17, 8) = try decode(#"{"cmd":"focus-window","windowId":17,"pid":8}"#),
              case .closeWindow(17, 8) = try decode(#"{"cmd":"close-window","windowId":17,"pid":8}"#),
              case .reveal(let target?) = try decode(#"{"cmd":"reveal","windowId":17,"pid":8}"#) else {
            Issue.record("Focus, close and reveal must preserve the window and its owner.")
            return
        }
        #expect(target.windowId == 17 && target.pid == 8)

        for fields in [
            #""windowId":0,"pid":8"#, #""windowId":17,"pid":0"#, #""windowId":17,"pid":-1"#,
            #""windowId":-1,"pid":8"#, #""windowId":4294967296,"pid":8"#, #""windowId":17,"pid":2147483648"#,
            #""windowId":null,"pid":8"#, #""windowId":17,"pid":null"#, #""windowId":17"#, #""pid":8"#,
        ] {
            for cmd in ["focus-window", "close-window", "reveal"] {
                #expect(throws: DecodingError.self) {
                    try decode(#"{"cmd":"\#(cmd)",\#(fields)}"#)
                }
            }
            #expect(throws: DecodingError.self) {
                try decode(#"{"cmd":"set-frames","frames":[{\#(fields),"frame":{"x":0,"y":0,"w":1,"h":1}}]}"#)
            }
        }
    }

    @Test static func onlyRevealMayOmitItsTarget() throws {
        for suffix in ["", #","windowId":null,"pid":null"#] {
            guard case .reveal(nil) = try decode(#"{"cmd":"reveal"\#(suffix)}"#) else {
                Issue.record("An absent reveal target selects the empty workspace.")
                return
            }
            for cmd in ["focus-window", "close-window"] {
                #expect(throws: DecodingError.self) { try decode(#"{"cmd":"\#(cmd)"\#(suffix)}"#) }
            }
            #expect(throws: DecodingError.self) {
                try decode(#"{"cmd":"set-frames","frames":[{"frame":{"x":0,"y":0,"w":1,"h":1}\#(suffix)}]}"#)
            }
        }
    }

    @Test static func allowsEmptyBatchesAndZeroSizeTilesOnNegativeDisplays() throws {
        let line = """
            {"cmd":"set-frames","frames":[
              {"windowId":4294967295,"pid":2147483647,"frame":{"x":-100.5,"y":-20,"w":0,"h":70}},
              {"windowId":1,"pid":2147483647,"frame":{"x":0,"y":-1,"w":10.5,"h":0}}]}
            """
        guard case .setFrames(let empty) = try decode(#"{"cmd":"set-frames","frames":[]}"#),
              case .setFrames(let frames) = try decode(line) else {
            Issue.record("A valid frame batch must reach the window server.")
            return
        }
        #expect(empty.isEmpty)
        #expect(frames.map(\.windowId) == [UInt32.max, 1])
        #expect(frames.map(\.pid) == [Int32.max, Int32.max])
        #expect(frames.map(\.frame) == [
            CGRect(x: -100.5, y: -20, width: 0, height: 70),
            CGRect(x: 0, y: -1, width: 10.5, height: 0),
        ])
    }

    @Test static func rejectsNegativeSizesAndOverflowingFarEdges() throws {
        for frame in [
            #"{"x":0,"y":0,"w":-1,"h":20}"#, #"{"x":0,"y":0,"w":20,"h":-1}"#,
            #"{"x":1e308,"y":0,"w":1e308,"h":0}"#, #"{"x":0,"y":1e308,"w":0,"h":1e308}"#,
        ] {
            let line = #"{"cmd":"set-frames","frames":[{"windowId":1,"pid":2,"frame":\#(frame)}]}"#
            do {
                _ = try decode(line)
                Issue.record("An invalid frame must reject the entire command.")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.last?.stringValue == "frame")
            }
        }
    }

    @Test static func rejectsRepeatedWindowNumbersAcrossProcesses() throws {
        for pid in [2, 3] {
            let line = """
                {"cmd":"set-frames","frames":[
                  {"windowId":1,"pid":2,"frame":{"x":0,"y":0,"w":5,"h":5}},
                  {"windowId":2,"pid":2,"frame":{"x":1,"y":0,"w":5,"h":5}},
                  {"windowId":1,"pid":\(pid),"frame":{"x":2,"y":0,"w":5,"h":5}}]}
                """
            do {
                _ = try decode(line)
                Issue.record("A window may have only one assignment, even when its process changes.")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.last?.stringValue == "frames")
            }
        }
    }

    @Test static func hotkeyFieldsFitCarbonWithoutNarrowing() throws {
        let line = """
            {"cmd":"register-hotkeys","hotkeys":[
              {"id":0,"keyCode":0,"modifiers":0},
              {"id":4294967295,"keyCode":4294967295,"modifiers":4294967295}]}
            """
        guard case .registerHotkeys(let keys) = try decode(line) else {
            Issue.record("Registration should accept Carbon's full unsigned range, including key number zero.")
            return
        }
        #expect(keys.map(\.id) == [0, UInt32.max])
        #expect(keys.map(\.keyCode) == [0, UInt32.max])
        #expect(keys.map(\.modifiers) == [0, UInt32.max])
        for invalid in [-1, 4294967296] {
            for entry in [
                #"{"id":\#(invalid),"keyCode":0,"modifiers":0}"#,
                #"{"id":0,"keyCode":\#(invalid),"modifiers":0}"#,
                #"{"id":0,"keyCode":0,"modifiers":\#(invalid)}"#,
            ] {
                #expect(throws: DecodingError.self) {
                    try decode(#"{"cmd":"register-hotkeys","hotkeys":[\#(entry)]}"#)
                }
            }
        }
    }

    @Test static func observationsKeepDefaultsAndZeroIdentifiers() throws {
        let screenLine = #"{"screenId":0,"frame":{"x":0,"y":0,"w":0,"h":0}}"#
        let screen = try JSONDecoder().decode(ScreenInfo.self, from: Data(screenLine.utf8))
        #expect(screen.screenId == 0 && screen.frame == .zero)
        #expect(screen.uuid.isEmpty && screen.name.isEmpty && screen.role == .primary)
        let windowLine = #"{"windowId":0,"pid":0,"frame":{"x":0,"y":0,"w":0,"h":0}}"#
        let entry = try JSONDecoder().decode(OverlayWindowEntry.self, from: Data(windowLine.utf8))
        #expect(entry.windowId == 0 && entry.pid == 0 && entry.workspaceTag == nil)
        #expect(!entry.isFloating && !entry.isFocused)
    }

    @Test static func creationAndQueryShareFlatWindowFields() throws {
        let window = WindowInfo(
            windowId: 3, pid: 7, title: nil, appName: "Editor", bundleId: nil, subrole: nil,
            isDialog: true, isFixedSize: false, hasCloseButton: true, hasFullscreenButton: false,
            frame: CGRect(x: -8, y: 3, width: 40, height: 5)
        )
        let event = try JSONEncoder().encode(IPCEvent.windowCreated(window))
        var fields = try #require(try JSONSerialization.jsonObject(with: event) as? [String: Any])
        #expect(fields.removeValue(forKey: "event") as? String == "window-created")
        #expect(fields["title"] is NSNull && fields["bundleId"] is NSNull && fields["subrole"] is NSNull)
        #expect(fields["frame"] as? [String: Int] == ["x": -8, "y": 3, "w": 40, "h": 5])
        let query = try JSONEncoder().encode(QueryWindowsResponse(windows: [window]))
        let response = try #require(try JSONSerialization.jsonObject(with: query) as? [String: Any])
        #expect(response["response"] as? String == "windows")
        #expect(response["windows"] as? NSArray == [fields] as NSArray)
    }
}
