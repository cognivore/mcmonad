import Foundation
import MCLocalSocket
import os

/// A serial, bounded outbox belonging to one accepted socket. Only the
/// worker waits for writability. A partial reply cannot be replayed, so a
/// timeout, write failure or exhausted queue ends this connection.
final class SocketWriter: Sendable {
    final class Identity: Sendable {}
    let identity = Identity()

    private static let logger = Logger(subsystem: "com.mcmonad.core", category: "SocketServer")
    private let stream: LocalStream
    private let worker = DispatchQueue(label: "com.mcmonad.core.socket-writer", qos: .userInitiated)

    // Charge both payload and dispatch overhead, including the in-flight
    // write. A pair of maximum-size snapshots still fits with its delimiters.
    private struct State {
        var open = true
        var pending = 0
        var bytes = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    static let maxPending = 1024
    static let maxBytes = 2 * (SocketServer.maxLineBytes + 1)

    init(_ stream: LocalStream) { self.stream = stream }

    var isOpen: Bool { state.withLock { $0.open } }

    @MainActor
    func enqueue(_ line: Data) {
        let accepted = state.withLock { state in
            guard state.open, state.pending < Self.maxPending, line.count <= Self.maxBytes - state.bytes
            else { return false }
            state.pending += 1
            state.bytes += line.count
            return true
        }
        guard accepted else {
            if disconnect() {
                Self.logger.warning("Client fell behind the \(Self.maxPending)-line or \(Self.maxBytes)-byte write limit; reconnect required")
            }
            return
        }
        let deadline = DispatchTime.now() + .seconds(SocketServer.writeTimeoutSeconds)
        worker.async { [self] in
            defer {
                state.withLock {
                    $0.pending -= 1
                    $0.bytes -= line.count
                }
            }
            guard isOpen else { return }
            do {
                try stream.write(line, by: deadline)
            } catch {
                if disconnect() {
                    Self.logger.warning("Writing \(line.count) bytes failed. \(error) Reconnect required.")
                }
            }
        }
    }

    /// EOF can mean the client closed just its request side. Let already
    /// accepted replies drain under their original deadlines. Only the
    /// accept worker waits, and a replacement never inherits this queue.
    func finish() {
        worker.sync { _ = disconnect() }
    }

    private func disconnect() -> Bool {
        let wasOpen = state.withLock { state in
            defer { state.open = false }
            return state.open
        }
        if wasOpen { stream.disconnect() }
        return wasOpen
    }
}
