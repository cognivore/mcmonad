import Foundation
@testable import MCWindowModel
import Testing

enum WindowCommandChecks {
    @Test static func snapshotKeepsOrderingAndAmbiguousWindowOwners() throws {
        func window(_ id: UInt32, _ pid: Int32) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: pid, appName: nil, title: "", bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: false, isFloating: false)
        }
        let hidden = try JSONDecoder().decode(OverlayHiddenWorkspace.self, from: Data(
            #"{"tag":"away","windows":[{"windowId":7,"pid":99,"frame":{"x":0,"y":0,"w":1,"h":1}}]}"#.utf8))
        let snap = OverlaySnapshot(debugOverlays: false, screens: [
            OverlayScreenEntry(screenId: 0, frame: .zero, workspaceTag: "empty", isActive: true, windows: []),
            OverlayScreenEntry(screenId: 1, frame: .zero, workspaceTag: "desk", isActive: false,
                               windows: [window(7, 42), window(9, 43)]),
        ], hiddenWorkspaces: [hidden], ignoredWindows: [])
        let roundTrip = try JSONDecoder().decode(OverlaySnapshot.self, from: JSONEncoder().encode(snap))
        #expect(roundTrip.screens.first?.workspaceTag == "empty")
        #expect(roundTrip.occupied.map(\.tag) == ["desk", "away"])
        #expect(roundTrip.occupied.map(\.onScreen) == [true, false])
        #expect(roundTrip.windows.map(\.window.windowId) == [7, 9, 7])
        #expect(roundTrip.windows.map(\.window.pid) == [42, 43, 99])
        #expect(roundTrip.windows.map(\.tag) == ["desk", "desk", "away"])
        #expect(roundTrip.uniqueWindows.map(\.window.windowId) == [9])
        let empty = OverlaySnapshot(debugOverlays: false, screens: [], hiddenWorkspaces: [], ignoredWindows: [])
        #expect(empty.occupied.isEmpty)
        #expect(empty.windows.first(where: { _ in true }) == nil)
    }

    static func decode(_ line: String) throws -> IPCCommand {
        try JSONDecoder().decode(IPCCommand.self, from: Data(line.utf8))
    }

    @Test static func unknownCommandIsRefusedWithoutEchoingTheInput() {
        do {
            _ = try decode(#"{"cmd":"PRIVATE-TAG","windowId":5,"pid":17}"#)
            Issue.record("An unrecognized command reached the executor")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.map(\.stringValue) == ["cmd"])
            #expect(!context.debugDescription.contains("PRIVATE-TAG"))
        } catch {
            Issue.record("Expected an unknown command diagnostic at the cmd field")
        }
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
        guard case .focusWindow(let focus) = try decode(#"{"cmd":"focus-window","windowId":17,"pid":8}"#),
              case .closeWindow(let close) = try decode(#"{"cmd":"close-window","windowId":17,"pid":8}"#),
              case .reveal(let target?) = try decode(#"{"cmd":"reveal","windowId":17,"pid":8}"#) else {
            Issue.record("Focus, close and reveal must preserve the window and its owner.")
            return
        }
        #expect(target.windowId == 17 && target.pid == 8)
        #expect(focus == target && close == target)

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
            windowId: 3, pid: 7, title: "Draft", appName: "Editor", bundleId: "test.editor", subrole: "AXSheet",
            isDialog: true, isFixedSize: false, hasCloseButton: true, hasFullscreenButton: false,
            frame: CGRect(x: -8, y: 3, width: 40, height: 5)
        )
        var fields = try jsonObject(IPCEvent.windowCreated(window))
        #expect(fields.removeValue(forKey: "event") as? String == "window-created")
        #expect(fields["title"] as? String == "Draft")
        #expect(fields["appName"] as? String == "Editor")
        #expect(fields["bundleId"] as? String == "test.editor")
        #expect(fields["subrole"] as? String == "AXSheet")
        #expect(fields["frame"] as? [String: Int] == ["x": -8, "y": 3, "w": 40, "h": 5])
        let response = try jsonObject(IPCEvent.queryWindowsResponse(windows: [window]))
        #expect(response["response"] as? String == "windows")
        #expect(response["windows"] as? NSArray == [fields] as NSArray)
    }

    @Test static func descriptionsReadLegacyOmissionsAndAlwaysWriteTheirKeys() throws {
        let common: [String: Any] = [
            "windowId": 5, "pid": 9, "frame": ["x": -12, "y": 4, "w": 320, "h": 240],
            "isDialog": false, "isFixedSize": true, "hasCloseButton": true, "hasFullscreenButton": false,
        ]
        let keys = ["title", "appName", "bundleId", "subrole"]
        for key in keys {
            for value: Any? in [nil, NSNull(), "", "Draft 📂"] {
                var old = common
                old[key] = value
                old["futureField"] = ["ignored": true]
                let wire = try JSONSerialization.data(withJSONObject: old)
                let window = try JSONDecoder().decode(WindowInfo.self, from: wire)
                var expected = common
                for field in keys { expected[field] = NSNull() }
                expected[key] = value ?? NSNull()
                let record = try jsonObject(window)
                #expect(record as NSDictionary == expected as NSDictionary)
                var event = try jsonObject(IPCEvent.windowCreated(window))
                #expect(event.removeValue(forKey: "event") as? String == "window-created")
                #expect(event as NSDictionary == expected as NSDictionary)
                let response = try jsonObject(IPCEvent.queryWindowsResponse(windows: [window]))
                #expect(response["windows"] as? NSArray == [expected] as NSArray)
            }
        }
    }

    private static func jsonObject(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test static func queriesUseTheResponseKeyAndNameThePayload() throws {
        let window = WindowInfo(
            windowId: 3, pid: 7, title: nil, appName: "Editor", bundleId: nil, subrole: nil,
            isDialog: false, isFixedSize: true, hasCloseButton: true, hasFullscreenButton: false,
            frame: CGRect(x: -8, y: 3, width: 40, height: 5)
        )
        let screen = ScreenInfo(
            screenId: 2, frame: CGRect(x: -100, y: 20, width: 1920, height: 1080),
            uuid: "u-2", name: "Side", role: .auxPrimary
        )

        let windowsEvent = try jsonObject(IPCEvent.queryWindowsResponse(windows: [window]))
        #expect(Set(windowsEvent.keys) == ["response", "windows"])
        #expect(windowsEvent["response"] as? String == "windows")

        let screensEvent = try jsonObject(IPCEvent.queryScreensResponse(screens: [screen]))
        #expect(Set(screensEvent.keys) == ["response", "screens"])
        #expect(screensEvent["response"] as? String == "screens")
        let encodedScreens = try #require(screensEvent["screens"] as? [[String: Any]])
        #expect(encodedScreens.first?["role"] as? String == "aux-primary")
        #expect(encodedScreens.first?["frame"] as? [String: Int] == ["x": -100, "y": 20, "w": 1920, "h": 1080])
    }

    @Test static func flatRectSynthesisPreservesWireKeysAndNullPolicies() throws {
        let rect = CGRect(x: -12, y: 4, width: 320, height: 240)
        let flat = ["x": -12, "y": 4, "w": 320, "h": 240]

        let window = WindowInfo(
            windowId: 5, pid: 9, title: nil, appName: nil, bundleId: nil, subrole: nil,
            isDialog: false, isFixedSize: false, hasCloseButton: true, hasFullscreenButton: true,
            frame: rect
        )
        let windowFields = try jsonObject(window)
        #expect(Set(windowFields.keys) == [
            "windowId", "pid", "title", "appName", "bundleId", "subrole",
            "isDialog", "isFixedSize", "hasCloseButton", "hasFullscreenButton", "frame",
        ])
        for key in ["title", "appName", "bundleId", "subrole"] {
            #expect(windowFields[key] is NSNull)
        }
        #expect(windowFields["frame"] as? [String: Int] == flat)
        let decodedWindow = try JSONDecoder().decode(WindowInfo.self, from: try JSONEncoder().encode(window))
        #expect(decodedWindow.windowId == 5 && decodedWindow.title == nil && decodedWindow.frame == rect)
        let minimalWindow = #"{"windowId":5,"pid":9,"isDialog":false,"isFixedSize":false,"hasCloseButton":true,"hasFullscreenButton":true,"frame":{"x":-12,"y":4,"w":320,"h":240}}"#
        let fromAbsent = try JSONDecoder().decode(WindowInfo.self, from: Data(minimalWindow.utf8))
        #expect(fromAbsent.title == nil && fromAbsent.appName == nil && fromAbsent.frame == rect)

        let screen = ScreenInfo(screenId: 1, frame: rect, uuid: "id-1", name: "Main", role: .secondary)
        let screenFields = try jsonObject(screen)
        #expect(Set(screenFields.keys) == ["screenId", "frame", "uuid", "name", "role"])
        #expect(screenFields["frame"] as? [String: Int] == flat)
        let screenFromNulls = try JSONDecoder().decode(
            ScreenInfo.self,
            from: Data(#"{"screenId":1,"frame":{"x":-12,"y":4,"w":320,"h":240},"uuid":null,"name":null,"role":null}"#.utf8)
        )
        #expect(screenFromNulls.uuid.isEmpty && screenFromNulls.name.isEmpty && screenFromNulls.role == .primary)

        let assignment = try JSONDecoder().decode(
            FrameAssignment.self,
            from: Data(#"{"windowId":5,"pid":9,"frame":{"x":-12,"y":4,"w":320,"h":240}}"#.utf8)
        )
        let assignmentFields = try jsonObject(assignment)
        #expect(Set(assignmentFields.keys) == ["windowId", "pid", "frame"])
        #expect(assignmentFields["frame"] as? [String: Int] == flat)

        let entry = OverlayWindowEntry(
            windowId: 5, pid: 9, appName: nil, title: nil, bundleId: nil, workspaceTag: nil,
            frame: rect, isFocused: true, isFloating: false
        )
        let entryFields = try jsonObject(entry)
        #expect(Set(entryFields.keys) == ["windowId", "pid", "frame", "isFocused", "isFloating"])
        #expect(entryFields["frame"] as? [String: Int] == flat)
        let entryFromNulls = try JSONDecoder().decode(
            OverlayWindowEntry.self,
            from: Data(#"{"windowId":5,"pid":9,"frame":{"x":-12,"y":4,"w":320,"h":240},"isFocused":null,"isFloating":null}"#.utf8)
        )
        #expect(!entryFromNulls.isFocused && !entryFromNulls.isFloating && entryFromNulls.frame == rect)

        let overlayScreen = OverlayScreenEntry(
            screenId: 1, frame: rect, workspaceTag: "o8", isActive: true, windows: [entry]
        )
        let overlayScreenFields = try jsonObject(overlayScreen)
        #expect(Set(overlayScreenFields.keys) == ["screenId", "frame", "workspaceTag", "isActive", "windows"])
        #expect(overlayScreenFields["frame"] as? [String: Int] == flat)
        let decodedOverlayScreen = try JSONDecoder().decode(
            OverlayScreenEntry.self, from: try JSONEncoder().encode(overlayScreen)
        )
        #expect(decodedOverlayScreen.frame == rect && decodedOverlayScreen.windows.count == 1)
    }

    @Test static func rejectsMalformedAndWrongTypeRecordFields() throws {
        // First decode the unmodified fixture, then change one field at a time.
        func check<T: Decodable>(_ type: T.Type, _ valid: [String: Any], _ changes: [(String, Any?)]) throws {
            let decoder = JSONDecoder()
            _ = try decoder.decode(type, from: JSONSerialization.data(withJSONObject: valid))
            for (key, value) in changes {
                var altered = valid
                altered[key] = value
                let data = try JSONSerialization.data(withJSONObject: altered)
                do {
                    _ = try decoder.decode(type, from: data)
                    Issue.record("\(type) accepted an invalid \(key)")
                } catch DecodingError.keyNotFound(let missing, let context) {
                    #expect((context.codingPath.first ?? missing).stringValue == key)
                } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
                    // Foundation can report a nonrepresentable integer at
                    // the document root. Only numeric ID probes allow this.
                    #expect((key == "windowId" || key == "screenId") && value is NSNumber)
                } catch DecodingError.typeMismatch(_, let context),
                        DecodingError.valueNotFound(_, let context),
                        DecodingError.dataCorrupted(let context) {
                    #expect(context.codingPath.first?.stringValue == key)
                }
            }
        }
        let rect = ["x": 0, "y": 0, "w": 1, "h": 1]
        let target: [String: Any] = ["windowId": 1, "pid": 2, "frame": rect]
        let short = ["x": 0, "y": 0, "w": 1]
        let badX: [String: Any] = ["x": "0", "y": 0, "w": 1, "h": 1]
        try check(FrameAssignment.self, target, [
            ("windowId", "1"), ("windowId", 1.5), ("pid", "2"), ("pid", true),
            ("frame", badX), ("frame", short),
            ("frame", ["x": 0, "y": 0, "w": true, "h": 1] as [String: Any]),
            ("frame", ["x": 0, "y": 0, "w": NSNull(), "h": 1] as [String: Any]),
        ])
        // A nonrepresentable number cannot be constructed via JSONSerialization.
        let overflow = #"{"windowId":1,"pid":2,"frame":{"x":1e309,"y":0,"w":1,"h":1}}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(FrameAssignment.self, from: Data(overflow.utf8))
        }
        try check(WindowInfo.self, [
            "windowId": 1, "pid": 2, "frame": rect, "isDialog": false, "isFixedSize": false,
            "hasCloseButton": true, "hasFullscreenButton": true,
        ], [
            ("title", 1), ("appName", ["Editor"]), ("bundleId", false), ("subrole", ["name": "dialog"]),
            ("windowId", -1), ("isDialog", "false"), ("frame", badX),
        ])
        try check(ScreenInfo.self, ["screenId": 0, "frame": rect], [
            ("screenId", "0"), ("screenId", 1.5), ("uuid", 1), ("name", false), ("role", "left"), ("frame", short),
        ])
        try check(OverlayWindowEntry.self, target, [
            ("isFocused", "true"), ("isFloating", 1), ("windowId", 4294967296),
            ("frame", ["x": 0, "y": 0, "w": "1", "h": 1] as [String: Any]),
        ])
        try check(OverlayScreenEntry.self, [
            "screenId": 0, "frame": rect, "workspaceTag": "1", "isActive": true, "windows": [],
        ], [("isActive", "true"), ("frame", nil)])
    }

    @Test static func eventEncodingPreservesNullsOmissionsAndFlatFrames() throws {
        let target = try #require(WindowTarget(observed: (7, 42)))
        let titleNil = try jsonObject(IPCEvent.windowTitleChanged(target, title: nil))
        #expect(Set(titleNil.keys) == ["event", "windowId", "pid", "title"])
        #expect(titleNil["title"] is NSNull)

        let linkWithoutTarget = try jsonObject(
            IPCEvent.linkOpened(id: 3, senderPids: [9], lastUsed: nil, retarget: true)
        )
        #expect(Set(linkWithoutTarget.keys) == ["event", "id", "senderPids", "retarget"])
        let linkWithTarget = try jsonObject(
            IPCEvent.linkOpened(id: 3, senderPids: [9], lastUsed: WindowTarget(observed: (5, 9)), retarget: false)
        )
        #expect(linkWithTarget["windowId"] as? Int == 5 && linkWithTarget["pid"] as? Int == 9)

        let start = try jsonObject(IPCEvent.timerStart(seconds: 60, label: "tea"))
        #expect(Set(start.keys) == ["event", "seconds", "label"])
        let snooze = try jsonObject(IPCEvent.timer(.snooze(seconds: 30, label: "tea", workspace: "3")))
        #expect(Set(snooze.keys) == ["event", "seconds", "label", "workspace"])
        let dismiss = try jsonObject(IPCEvent.timer(.dismiss(label: "tea", workspace: "3")))
        #expect(Set(dismiss.keys) == ["event", "label", "workspace"])
        let jump = try jsonObject(IPCEvent.timer(.jump(label: "tea", workspace: "3")))
        #expect(Set(jump.keys) == ["event", "label", "workspace"])

        let rectA = CGRect(x: 1, y: 2, width: 30, height: 40)
        let rectB = CGRect(x: 5, y: 6, width: 70, height: 80)
        let requested = try JSONDecoder().decode(FrameAssignment.self, from: Data(
            #"{"windowId":7,"pid":42,"frame":{"x":1,"y":2,"w":30,"h":40}}"#.utf8
        ))
        let defied = try jsonObject(IPCEvent.windowFrameDefied(requested, frame: rectB))
        #expect(defied["windowId"] as? Int == 7 && defied["pid"] as? Int == 42)
        for (event, name) in [
            (IPCEvent.windowDragCompleted(target, frame: rectB), "window-drag-completed"),
            (.menuFocusWindow(target), "menu-focus-window"),
            (.mouseEnteredWindow(target), "mouse-entered-window"),
            (.focusedWindowChanged(target), "focused-window-changed"),
        ] {
            let encoded = try jsonObject(event)
            #expect(encoded["event"] as? String == name)
            #expect(encoded["windowId"] as? Int == 7 && encoded["pid"] as? Int == 42)
        }
        #expect(defied["event"] as? String == "window-frame-defied")
        #expect(defied["want"] as? [String: Int] == ["x": 1, "y": 2, "w": 30, "h": 40])
        #expect(defied["frame"] as? [String: Int] == ["x": 5, "y": 6, "w": 70, "h": 80])

        let fact = IgnoredAttributionFact(windowId: 9, pid: 12, frame: FlatRect(rectA))
        let attribution = try jsonObject(IPCEvent.ignoredAttributionQuery(screenFrame: rectB, windows: [fact]))
        #expect(attribution["event"] as? String == "ignored-attribution-query")
        #expect(attribution["screenFrame"] as? [String: Int] == ["x": 5, "y": 6, "w": 70, "h": 80])
    }
}
