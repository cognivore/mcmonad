import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

/// A command may finish long after its invocation. The old peer's last
/// observations are uncertain after EOF, but a successful reply observed
/// by a replacement must belong to that replacement. Run each schedule
/// through the same reader, command handlers and writer used after accept.
@Suite(.serialized)
enum SocketHistoryChecks {
    enum Step: Sendable {
        case finish(Int), disconnect, reconnect
    }

    // Two admitted queries, one reconnect. Place the two independent
    // completions in every position, retaining disconnect < reconnect.
    static let histories: [[Step]] = (0..<3).flatMap { second in
        (0..<4).map { first in
            var steps: [Step] = [.disconnect, .reconnect]
            steps.insert(.finish(2), at: second)
            steps.insert(.finish(1), at: first)
            return steps
        }
    }

    @MainActor
    final class Pending {
        var finish: [Int: () async -> Void] = [:]
        var effects: [Int] = []

        func admit(_ id: Int, to server: SocketServer) {
            let (waiting, gate) = AsyncStream<Void>.makeStream()
            let work = Task { @MainActor in
                for await _ in waiting {}
                if server.isCurrent { effects.append(id) }
                if id == 1 {
                    server.send(.timer(.fired(id: id)))
                } else {
                    server.sendRaw(Data(#"{"event":"timer-fired","id":2}"#.utf8))
                }
            }
            finish[id] = {
                gate.finish()
                await work.value
            }
            server.send(.timer(.cancel(id: id)))
        }
    }

    struct Reply: Decodable, Equatable {
        let event: String
        let id: Int?

        static func next(_ peer: SocketPeer) async throws -> Reply {
            let line = try await peer.read()
            return try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
        }
    }

    @Test(arguments: histories)
    @MainActor static func noRepliesCrossReconnect(_ history: [Step]) async throws {
        let server = SocketServer()
        let pending = Pending()
        var disconnects = 0
        server.onClientDisconnected = { [weak server] in
            #expect(server?.isCurrent == false)
            disconnects += 1
        }
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        server.onCommand = { [weak server] command in
            guard let server else { return }
            switch command {
            case .queryWindows: pending.admit(1, to: server)
            case .queryScreens: pending.admit(2, to: server)
            default: Issue.record("Only our two synthetic queries should reach the dispatcher.")
            }
        }

        let first = try SocketPeer(server)
        let ready = Reply(event: "ready", id: nil)
        try #require(try await Reply.next(first) == ready)
        try await first.write(Data("{\"cmd\":\"query-windows\"}\n{\"cmd\":\"query-screens\"}\n".utf8))
        for id in [1, 2] {
            try #require(try await Reply.next(first) == Reply(event: "timer-cancel", id: id))
        }

        var current: SocketPeer? = first
        var expected: [Int] = []
        for step in history {
            switch step {
            case .disconnect:
                try await first.close()
                current = nil
            case .reconnect:
                let second = try SocketPeer(server)
                try #require(try await Reply.next(second) == ready)
                current = second
            case .finish(let id):
                let callback = pending.finish.removeValue(forKey: id)
                let finish = try #require(callback)
                await finish()
                if current === first {
                    expected.append(id)
                    #expect(try await Reply.next(first) == Reply(event: "timer-fired", id: id))
                }
            }
        }

        // A notification outside either command belongs to the live socket.
        // Its position fences all earlier sends, so no negative read timeout
        // or guessed callback delay is needed to detect stale replies.
        #expect(pending.effects == expected)
        #expect(disconnects == 1)
        let replacement = try #require(current)
        server.send(.timer(.cancelAll))
        let observed = try await Reply.next(replacement)
        #expect(observed == Reply(event: "timer-cancel-all", id: nil))
        try await replacement.close()
        #expect(disconnects == 2)
    }

    @Test @MainActor static func readyPrecedesFragmentedAndCoalescedCommands() async throws {
        let server = SocketServer()
        var admitted: [Int] = []
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        server.onCommand = { [weak server] command in
            guard case .desktop(.setWorkspaceIndicator(let tag)) = command, let id = Int(tag) else {
                Issue.record("The peer only sends numbered workspace commands.")
                return
            }
            admitted.append(id)
            if id == 255 { server?.send(.timer(.cancelAll)) }
        }
        let peer = try SocketPeer(server)
        let body = (0..<256).map { "{\"cmd\":\"set-workspace-indicator\",\"tag\":\"\($0)\"}\n" }.joined()
        let bytes = Data(body.utf8)
        try await peer.write(Data(bytes.prefix(11)))
        try await peer.write(Data(bytes.dropFirst(11)))
        #expect(try await Reply.next(peer) == Reply(event: "ready", id: nil))
        #expect(try await Reply.next(peer) == Reply(event: "timer-cancel-all", id: nil))
        #expect(admitted == Array(0..<256))
        try await peer.close()
    }

    @Test @MainActor static func rejectsBadBatchesBeforeDispatchAndKeepsTheConnection() async throws {
        let server = SocketServer()
        server.onCommand = { [weak server] command in
            guard case .queryScreens = command else {
                Issue.record("Only the final query should reach the dispatcher.")
                return
            }
            server?.send(.ready)
        }
        let peer = try SocketPeer(server)
        let commands = [
            #"{"cmd":"set-frames","frames":[{"windowId":1,"pid":2,"frame":{"x":0,"y":0,"w":4,"h":4}},{"windowId":2,"pid":2,"frame":{"x":0,"y":0,"w":-4,"h":4}}]}"#,
            #"{"cmd":"reveal","pid":2}"#,
            #"{"cmd":"register-hotkeys","hotkeys":[{"id":-1,"keyCode":0,"modifiers":0}]}"#,
            #"{"cmd":"query-screens"}"#,
        ]
        try await peer.write(Data((commands.joined(separator: "\n") + "\n").utf8))
        #expect(try await Reply.next(peer) == Reply(event: "ready", id: nil))
        try await peer.close()
    }

    @Test @MainActor static func checksLineLimitEvenWhenNewlineArrivesWithLastByte() async throws {
        let server = SocketServer()
        var admitted = 0
        server.onCommand = { [weak server] _ in
            admitted += 1
            server?.send(.timer(.cancelAll))
        }
        let peer = try SocketPeer(server)
        var full = Data(#"{"cmd":"query-windows"}"#.utf8)
        full.append(Data(repeating: 0x20, count: SocketServer.maxLineBytes - full.count))
        try await peer.write(full)
        try await peer.write(Data([0x0a]))
        try #require(try await Reply.next(peer) == Reply(event: "timer-cancel-all", id: nil))

        try await peer.write(full)
        try await peer.write(Data([0x20, 0x0a]))
        try await peer.waitForDisconnect()
        #expect(admitted == 1)
    }

    @Test @MainActor static func stalledReaderDoesNotBlockMainActor() async throws {
        let server = SocketServer()
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        let stalled = try SocketPeer(server, sendBuffer: 4096)
        try #require(try await Reply.next(stalled) == Reply(event: "ready", id: nil))
        let payload = Data(repeating: 0x20, count: 1 << 20)
        let start = ContinuousClock.now
        server.sendRaw(payload)
        #expect(start.duration(to: .now) < .seconds(1), "The main thread waited on a blocked socket.")
        try await stalled.waitForDisconnect()
        #expect(start.duration(to: .now) >= .seconds(1), "A transient pause should have time to recover.")

        let replacement = try SocketPeer(server)
        #expect(try await Reply.next(replacement) == Reply(event: "ready", id: nil))
        try await replacement.close()
    }

    @Test @MainActor static func shortWritesPreserveMessageBoundaries() async throws {
        let server = SocketServer()
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        let peer = try SocketPeer(server, sendBuffer: 4096)
        try #require(try await Reply.next(peer) == Reply(event: "ready", id: nil))
        var payload = Data(#"{"response":"screens","screens":[]}"#.utf8)
        payload.append(Data(repeating: 0x20, count: 1 << 18))
        server.sendRaw(payload)
        server.send(.timer(.cancelAll))
        payload.append(0x0a)
        let received = try await peer.read(count: payload.count)
        #expect(received == payload)
        #expect(try await Reply.next(peer) == Reply(event: "timer-cancel-all", id: nil))
        try await peer.close()
    }

    @Test @MainActor static func eofDrainsAcceptedRepliesButNeverExecutesAnUnterminatedCommand() async throws {
        let server = SocketServer()
        var admitted = 0
        let payload = Data(repeating: 0x20, count: 1 << 18)
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        server.onCommand = { [weak server] _ in
            admitted += 1
            server?.sendRaw(payload)
        }
        let peer = try SocketPeer(server, sendBuffer: 4096)
        try #require(try await Reply.next(peer) == Reply(event: "ready", id: nil))
        try await peer.write(Data("{\"cmd\":\"query-screens\"}\n{\"cmd\":\"query-windows\"}".utf8))
        try peer.finishSending()
        let reply = try await peer.read(count: payload.count + 1)
        #expect(reply == payload + Data([0x0a]))
        try await peer.waitForDisconnect()
        #expect(admitted == 1)
    }

    enum Limit: Sendable { case messages, bytes }

    @Test(arguments: [Limit.messages, .bytes])
    @MainActor static func boundedOutbox(_ limit: Limit) async throws {
        let server = SocketServer()
        server.onClientConnected = { [weak server] in server?.send(.ready) }
        let stalled = try SocketPeer(server, sendBuffer: 4096)
        try #require(try await Reply.next(stalled) == Reply(event: "ready", id: nil))
        let start = ContinuousClock.now
        switch limit {
        case .messages:
            server.sendRaw(Data(repeating: 0x20, count: 1 << 20))
            for _ in 0..<SocketWriter.maxPending { server.send(.timer(.cancelAll)) }
        case .bytes:
            let line = Data(repeating: 0x20, count: SocketServer.maxLineBytes)
            server.sendRaw(line)
            server.sendRaw(line)
            server.send(.timer(.cancelAll))
        }
        try await stalled.waitForDisconnect()
        #expect(start.duration(to: .now) < .seconds(1), "A full queue should disconnect before the write timeout.")
    }
}
