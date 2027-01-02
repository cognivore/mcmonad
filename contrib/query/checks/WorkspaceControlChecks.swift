import Foundation
@testable import MCLocalSocket
import os
@testable import MCQuery
@testable import MCWindowModel
import Testing

enum WorkspaceControlChecks {
    private static let request = Data(#"["v1","shift","11","101","1","o8"]"#.utf8)
    private static let reply = #"{"version":1,"ok":true,"state":{}}"#

    private static func sockets() throws -> (caller: FileHandle, server: LocalStream) {
        var ends: [Int32] = [-1, -1]
        let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
        try #require(result == 0, "Could not create a pair of local test sockets (errno \(errno)).")
        return (FileHandle(fileDescriptor: ends[0], closeOnDealloc: true),
                try LocalStream(FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)))
    }

    private static func failure(_ data: Data) -> String? {
        struct Rejection: Decodable {
            let version: Int
            let ok: Bool
            let error: String
            let message: String
        }
        guard let response = try? JSONDecoder().decode(Rejection.self, from: data),
              response.version == 1, !response.ok, !response.message.isEmpty else { return nil }
        return response.error
    }

    @Test static func malformedOrUnverifiedCallsNeverReachTheBrain() throws {
        let pair = try sockets()
        defer { try? pair.caller.close() }
        let control = WorkspaceControl()
        for invalid in [
            Data(#"{"senderPids":[41],"from":"fake"}"#.utf8),
            Data(#"["v1","view",42]"#.utf8),
            Data(#"["v1","shift","11","101","1","o8","extra"]"#.utf8),
            Data(#"["v1","shift","11","101","1","o8","--if-current"]"#.utf8),
            Data(#"["v1","shift","11","101","1","o8","--other","rev"]"#.utf8),
            Data(#"["v1","view","11","101","1","o8","--if-current","rev"]"#.utf8),
            Data(#"["v2","shift","11","101","1","o8","--if-current","rev"]"#.utf8),
            Data(#"["v1","shift","11","101","1","o8","--if-current","rev","extra"]"#.utf8),
            Data(#"["v1","status"]"#.utf16.flatMap { [UInt8($0), 0] }),
            request + Data(repeating: 32, count: 4097 - request.count),
        ] {
            let result = control.query(invalid, on: pair.server) { _ in
                Issue.record("Malformed input reached the brain.")
            }
            #expect(failure(result) == "InvalidRequest")
        }
        let loose = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(loose >= 0)
        let unconnected = try LocalStream(FileHandle(fileDescriptor: loose, closeOnDealloc: true))
        let denied = control.query(request, on: unconnected) { _ in Issue.record("An unverified peer reached the brain.") }
        #expect(failure(denied) == "UnverifiedPeer")
    }

    @Test static func aTimedOutShiftCannotAnswerStatusOrItsRetry() throws {
        let pair = try sockets()
        defer { try? pair.caller.close() }
        let control = WorkspaceControl()
        var expired: UUID?
        let late = control.query(request, on: pair.server, timeout: .milliseconds(0)) {
            guard case .workspaceRequest(let id, _, _, _) = $0 else {
                Issue.record("The core must send a workspace request.")
                return
            }
            expired = id
        }
        #expect(failure(late) == "Unconfirmed")
        let old = try #require(expired)
        var seen: Set<UUID> = [old]
        // As in the Haskell replay, the first shift committed. Deliver its
        // withheld reply while status is pending, then again during retry.
        let status = Data(#"["v1","status"]"#.utf8)
        let stale = #"{"version":1,"ok":false,"error":"StaleWindow","message":"Refresh status."}"#
        for (line, expected) in [(status, reply), (request, stale)] {
            let data = control.query(line, on: pair.server, timeout: .milliseconds(0)) {
                guard case .workspaceRequest(let id, _, _, _) = $0 else {
                    Issue.record("Expected a workspace request to reconcile the timed-out shift.")
                    return
                }
                let fresh = seen.insert(id).inserted
                #expect(fresh)
                #expect(control.deliver(old, reply: reply, from: "1", workspace: "o8") == nil)
                #expect(control.deliver(id, reply: expected, from: nil, workspace: nil) == nil)
            }
            #expect(data == Data(expected.utf8))
        }
        #expect(control.deliver(old, reply: reply, from: "1", workspace: "o8") == nil)
    }

    @Test static func onlyTheFirstMatchingReplyCanAnnouncePlacement() throws {
        let pair = try sockets()
        defer { try? pair.caller.close() }
        let control = WorkspaceControl()
        let line = request + Data(repeating: 32, count: 4096 - request.count)
        let result = control.query(line, on: pair.server, timeout: .milliseconds(0)) { event in
            guard case .workspaceRequest(let id, _, let pids, let args) = event else {
                Issue.record("The core must send a workspace request.")
                return
            }
            #expect(args == ["v1", "shift", "11", "101", "1", "o8"])
            #expect(pids.first == getpid())
            #expect(control.deliver(id, reply: reply + "\n{}", from: "x", workspace: "fake") == nil)
            let notice = control.deliver(id, reply: reply, from: "w\n->", workspace: "o8")
            #expect(notice?.sender.contains("/") == false)
            #expect(notice?.from == "w_-_")
            #expect(notice?.to == "o8")
            #expect(control.deliver(id, reply: "{}", from: "x", workspace: "fake") == nil)
        }
        #expect(result == Data(reply.utf8))
    }

    @Test static func fourPendingCallsCanFinishInReverseOrderAndReleaseCapacity() throws {
        let pair = try sockets()
        defer { try? pair.caller.close() }
        let control = WorkspaceControl()
        // Each nested send holds its parent open. No scheduler timing is needed.
        func call(_ depth: Int) {
            let response = #"{"version":1,"ok":true,"state":{"current":"\#(depth)"}}"#
            let data = control.query(request, on: pair.server, timeout: .milliseconds(0)) { event in
                guard depth < 4, case .workspaceRequest(let id, _, _, _) = event else {
                    Issue.record("Only four outstanding requests may reach the brain.")
                    return
                }
                call(depth + 1)
                #expect(control.deliver(id, reply: response, from: nil, workspace: nil) == nil)
            }
            if depth == 4 {
                #expect(failure(data) == "Busy")
            } else {
                #expect(data == Data(response.utf8))
            }
        }
        call(0)
        call(0)
    }

    @Test static func workspaceRequestWire() throws {
        let id = UUID()
        let event = IPCEvent.workspaceRequest(id: id, issued: 12, senderPids: [19], args: ["v1", "status"])
        let line = try JSONEncoder().encode(event)
        let fields = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(fields["event"] as? String == "workspace-request")
        #expect(fields["id"] as? String == id.uuidString)
        #expect(fields["issued"] as? Double == 12)
        #expect(fields["senderPids"] as? [Int] == [19])
        #expect(fields["args"] as? [String] == ["v1", "status"])
    }

    /// Exercise the real one-line reader and writer using anonymous sockets.
    /// The worker waits for a main-actor reply exactly as the query server does.
    private static func exchange(_ input: String, with query: QueryServer) async throws -> String {
        let pair = try sockets()
        // Keep the worker's handle alive while checking for EOF. Waiting
        // for its last reference to be released would deadlock this caller.
        var wait = timeval(tv_sec: 4, tv_usec: 0)
        try #require(setsockopt(pair.caller.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &wait,
                               socklen_t(MemoryLayout<timeval>.size)) == 0)
        try pair.caller.write(contentsOf: Data(input.utf8))
        try #require(shutdown(pair.caller.fileDescriptor, SHUT_WR) == 0)
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                query.serve(pair.server)
                done.resume()
            }
        }
        return try withExtendedLifetime(pair.server) {
            String(decoding: try pair.caller.readToEnd() ?? Data(), as: UTF8.self)
        }
    }

    @MainActor @Test static func withdrawnLinkReleasesTheRouterBeforeTheQueuedTurn() async throws {
        // Keep the main queue occupied until the deadline, then inspect the
        // retained state before allowing the late callback to run.
        final class Payload: Sendable {}
        weak var held: Payload?
        do {
            let item = Payload()
            held = item
            let query = QueryServer(
                enqueue: { _ in Issue.record("Link offers must not be sent over the brain socket.") },
                frameReader: { { _, _ in Issue.record("A link offer must not read AX frames."); return nil } },
                openLink: { [item] _, _ in
                    withExtendedLifetime(item) {
                        Issue.record("A withdrawn offer must never reach the router.")
                        return true
                    }
                }
            )
            let accepted = try query.offer(.init(link: #require(.init("https://example.org/")), senderPids: []),
                                           until: .now())
            #expect(!accepted)
        }
        #expect(held == nil)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @MainActor @Test static func attributionUsesTheEchoedFrame() async throws {
        let target = CGRect(x: 0, y: 0, width: 10, height: 10)
        // Withhold the first answer until the next query for the same frame.
        // Reply inline to the second so AppKit load cannot consume its budget.
        let recipient = OSAllocatedUnfairLock(initialState: Optional<QueryServer>.none)
        defer { recipient.withLock { $0 = nil } }
        let query = QueryServer(
            enqueue: { event in
                guard case .ignoredAttributionQuery(let frame, let facts) = event else {
                    Issue.record("Expected an attribution request for the ignored window.")
                    return
                }
                #expect(frame == target)
                if facts.map(\.windowId) == [70] { return }
                #expect(facts.map(\.windowId) == [71])
                #expect(facts.map(\.pid) == [12])
                let server = recipient.withLock { $0 }
                server?.deliver(screenFrame: frame, windowIds: [70]) // impossible for the second probe
                server?.deliver(screenFrame: frame, windowIds: [71, 71]) // more than the offered facts
                server?.deliver(screenFrame: frame.offsetBy(dx: 0.5, dy: 0), windowIds: [])
                server?.deliver(screenFrame: frame.offsetBy(dx: 0, dy: 0.49), windowIds: [71])
                server?.deliver(screenFrame: frame, windowIds: [])
            },
            frameReader: { { wid, pid in (wid == 70 || wid == 71) && pid == 12 ? target : nil } },
            openLink: { _, _ in Issue.record("A screen lookup opened a link."); return false }
        )
        recipient.withLock { $0 = query }
        let screen = OverlayScreenEntry(screenId: 0, frame: target, workspaceTag: "1", isActive: true, windows: [])
        for (id, expected) in [(70, "[]"), (71, "[71]")] {
            let item = Data(#"{"windowId":\#(id),"pid":12}"#.utf8)
            let live = try JSONDecoder().decode(OverlayIgnoredWindow.self, from: item)
            query.update(OverlaySnapshot(debugOverlays: false, screens: [screen], hiddenWorkspaces: [], ignoredWindows: [live]))
            let request = #"{"screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#
            let response = try await exchange(request + "\n", with: query)
            #expect(response == "{\"windowIds\":\(expected)}\n")
        }
    }

    @MainActor @Test static func attributionOnlyRemovesSubmittedFacts() async throws {
        let target = CGRect(x: 0, y: 0, width: 10, height: 10)
        let screen = OverlayScreenEntry(screenId: 0, frame: target, workspaceTag: "1", isActive: true, windows: [])
        let ignored = try JSONDecoder().decode([OverlayIgnoredWindow].self, from: Data(
            #"[{"windowId":70,"pid":12},{"windowId":71,"pid":12},{"windowId":72,"pid":12}]"#.utf8
        ))
        for impossible: [UInt32] in [[71, 71], [72, 70]] {
            let recipient = OSAllocatedUnfairLock(initialState: Optional<QueryServer>.none)
            defer { recipient.withLock { $0 = nil } }
            let query = QueryServer(
                enqueue: { event in
                    guard case .ignoredAttributionQuery(let frame, let facts) = event else {
                        Issue.record("Expected an ignored-window query.")
                        return
                    }
                    #expect(facts.map(\.windowId) == [70, 71, 72])
                    let server = recipient.withLock { $0 }
                    server?.deliver(screenFrame: frame, windowIds: impossible)
                    server?.deliver(screenFrame: frame, windowIds: [70, 72])
                },
                frameReader: { { _, _ in target } },
                openLink: { _, _ in Issue.record("A screen lookup opened a link."); return false }
            )
            recipient.withLock { $0 = query }
            query.update(OverlaySnapshot(debugOverlays: false, screens: [screen], hiddenWorkspaces: [], ignoredWindows: ignored))
            let request = #"{"screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#
            let response = try await exchange(request + "\n", with: query)
            #expect(response == "{\"windowIds\":[70,72]}\n")
        }
    }

    @MainActor @Test static func oneCallPerClientPreservesBothLegacyProtocols() async throws {
        let revision = UUID()
        let guardedStatus = ["v1", "status", "--guarded"]
        let guardedReply = #"{"version":1,"ok":true,"revision":"\#(revision.uuidString)","state":{}}"#
        var control: WorkspaceControl?
        var commands: [[String]] = []
        var links: [[Int32]] = []
        let send: @MainActor @Sendable (IPCEvent) -> Void = { event in
            guard case .workspaceRequest(let id, _, let pids, let args) = event else {
                Issue.record("The fixture only expects workspace requests.")
                return
            }
            commands.append(args)
            #expect(pids.first == getpid())
            #expect(id != revision)
            let response = args == guardedStatus ? guardedReply : reply
            #expect(control?.deliver(id, reply: response, from: nil, workspace: nil) == nil)
        }
        let query = QueryServer(
            enqueue: { event in Task { @MainActor in send(event) } },
            frameReader: { { _, _ in nil } },
            openLink: { _, pids in links.append(pids); return !pids.isEmpty }
        )
        control = query.control
        let screen = #"{"screenFrame":{"x":0,"y":0,"w":10,"h":10},"args":["v1","view","o8"]}"#
        let browser = #"{"openLink":"https://example.org/","senderPids":[41]}"#
        let status = #"["v1","status"]"#
        let windowReply = try await exchange(screen + "\n", with: query)
        let linkReply = try await exchange(browser + "\n", with: query)
        let noSender = #"{"openLink":"https://example.org/","senderPids":[]}"#
        let refused = try await exchange(noSender + "\n", with: query)
        let incomplete = try await exchange(status, with: query)
        let statusReply = try await exchange(" \t" + status + "\n" + status + "\n", with: query)
        #expect(windowReply == "{\"windowIds\":[]}\n")
        #expect(linkReply == "{\"accepted\":true}\n")
        #expect(refused == "{\"accepted\":false}\n")
        #expect(incomplete.isEmpty)
        #expect(statusReply == reply + "\n")
        #expect(commands == [["v1", "status"]])
        let view = ["v1", "view", "o8", "--if-current", revision.uuidString]
        let shift = ["v1", "shift", "11", "101", "1", "o8", "--if-current", revision.uuidString]
        for (args, expected) in [(guardedStatus, guardedReply), (view, reply), (shift, reply)] {
            let line = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
            let padded = line + String(repeating: " ", count: 4096 - line.utf8.count)
            let accepted = try await exchange(padded + "\n", with: query)
            let rejected = try await exchange(padded + " \n", with: query)
            #expect(accepted == expected + "\n")
            #expect(failure(Data(rejected.utf8)) == "InvalidRequest")
        }
        #expect(commands == [["v1", "status"], guardedStatus, view, shift])
        #expect(links == [[41], []])
    }

    @MainActor @Test static func ambiguousObjectRequestsTriggerNoEffects() async throws {
        let target = CGRect(x: 0, y: 0, width: 10, height: 10)
        let query = QueryServer(
            enqueue: { _ in Issue.record("An ambiguous or malformed object reached the brain.") },
            frameReader: { { _, _ in Issue.record("An ambiguous or malformed object read AX frames."); return nil } },
            openLink: { _, _ in Issue.record("An ambiguous or non-web link opened a browser."); return true }
        )
        let live = try JSONDecoder().decode(OverlayIgnoredWindow.self, from: Data(#"{"windowId":71,"pid":12}"#.utf8))
        query.update(OverlaySnapshot(debugOverlays: false, screens: [
            OverlayScreenEntry(screenId: 0, frame: target, workspaceTag: "1", isActive: true, windows: [])
        ], hiddenWorkspaces: [], ignoredWindows: [live]))

        for rejected in [
            #"{"openLink":"https://example.org/","senderPids":[41],"screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#,
            #"{"openLink":"https://example.org/","screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#,
            #"{"openLink":null,"screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#,
            #"{"openLink":"https://example.org/","senderPids":[41],"screenFrame":null}"#,
            #"{"args":["v1","status"]}"#,
        ] {
            let response = try await exchange(rejected + "\n", with: query)
            #expect(response.isEmpty)
        }
        // Unambiguous non-http links keep the legacy refused reply without dispatching.
        let refused = try await exchange(#"{"openLink":"file:///etc/passwd","senderPids":[41]}"# + "\n", with: query)
        #expect(refused == "{\"accepted\":false}\n")
    }

    @MainActor @Test static func screenQueriesKeepOrderAndReadOneFreshBatch() async throws {
        func window(_ id: UInt32) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: 1, appName: nil, title: nil, bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: false, isFloating: false)
        }
        let left = CGRect(x: 0, y: 0, width: 100, height: 100)
        let right = left.offsetBy(dx: 100, dy: 0)
        let screens = [
            OverlayScreenEntry(screenId: 0, frame: left, workspaceTag: "1", isActive: true, windows: [window(1), window(2)]),
            OverlayScreenEntry(screenId: 1, frame: right, workspaceTag: "2", isActive: false, windows: [window(3)]),
        ]
        let ignored = try JSONDecoder().decode([OverlayIgnoredWindow].self, from: Data(
            #"[{"windowId":50,"pid":12},{"windowId":51,"pid":12}]"#.utf8
        ))
        let batches = OSAllocatedUnfairLock(initialState: 0)
        let recipient = OSAllocatedUnfairLock(initialState: Optional<QueryServer>.none)
        defer { recipient.withLock { $0 = nil } }
        let query = QueryServer(
            enqueue: { event in
                guard case .ignoredAttributionQuery(let frame, let facts) = event else {
                    Issue.record("Expected an ignored-window query.")
                    return
                }
                #expect(facts.map(\.windowId) == [50, 51])
                #expect(facts.map(\.pid) == [12, 12])
                let frames = facts.map(\.frame.cgRect)
                #expect(frames == [left, left] || frames == [right, right])
                let ids: [UInt32] = frames.first == left ? [50] : [51]
                recipient.withLock { $0 }?.deliver(screenFrame: frame, windowIds: ids)
            },
            frameReader: {
                let batch = batches.withLock { $0 += 1; return $0 }
                return { _, _ in batch == 1 ? left : right }
            },
            openLink: { _, _ in Issue.record("A screen lookup opened a link."); return false }
        )
        recipient.withLock { $0 = query }
        func expectScreen(_ x: Int, _ expected: String) async throws {
            let request = #"{"screenFrame":{"x":\#(x),"y":1,"w":100,"h":100}}"#
            let response = try await exchange(request + "\n", with: query)
            #expect(response == "{\"windowIds\":\(expected)}\n")
        }
        try await expectScreen(0, "[]")
        query.update(OverlaySnapshot(debugOverlays: false, screens: [], hiddenWorkspaces: [], ignoredWindows: ignored))
        try await expectScreen(0, "[]")
        query.update(OverlaySnapshot(debugOverlays: false, screens: screens, hiddenWorkspaces: [], ignoredWindows: []))
        try await expectScreen(0, "[1,2]")
        try await expectScreen(100, "[3]")
        try await expectScreen(102, "[3]")
        try await expectScreen(50, "[1,2]")
        #expect(batches.withLock { $0 } == 0)
        query.update(OverlaySnapshot(debugOverlays: false, screens: screens, hiddenWorkspaces: [], ignoredWindows: ignored))
        try await expectScreen(0, "[1,2,50]")
        try await expectScreen(0, "[1,2,51]")
        #expect(batches.withLock { $0 } == 2)
    }

    @MainActor @Test static func emptyIgnoredFactsSkipBrainAttribution() async throws {
        let target = CGRect(x: 0, y: 0, width: 10, height: 10)
        let probed = OSAllocatedUnfairLock(initialState: [UInt32]())
        let query = QueryServer(
            enqueue: { _ in Issue.record("Empty ignored facts must not query the brain.") },
            frameReader: { { wid, _ in
                probed.withLock { $0.append(wid) }
                return nil
            } },
            openLink: { _, _ in Issue.record("A screen lookup opened a link."); return false }
        )
        let managed = OverlayWindowEntry(
            windowId: 5, pid: 10, appName: nil, title: nil, bundleId: nil,
            workspaceTag: "1", frame: target, isFocused: true, isFloating: false
        )
        let ignored = try JSONDecoder().decode(
            [OverlayIgnoredWindow].self,
            from: Data(#"[{"windowId":71,"pid":12},{"windowId":72,"pid":13}]"#.utf8)
        )
        query.update(OverlaySnapshot(debugOverlays: false, screens: [
            OverlayScreenEntry(screenId: 0, frame: target, workspaceTag: "1", isActive: true, windows: [managed])
        ], hiddenWorkspaces: [], ignoredWindows: ignored))

        let screen = #"{"screenFrame":{"x":0,"y":0,"w":10,"h":10}}"#
        let response = try await exchange(screen + "\n", with: query)
        #expect(response == "{\"windowIds\":[5]}\n")
        #expect(probed.withLock { $0 } == [71, 72])
    }
}
