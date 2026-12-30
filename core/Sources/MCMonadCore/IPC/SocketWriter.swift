import Foundation
import os

/// A serial, bounded outbox belonging to one accepted socket. Only the
/// worker waits for writability. A partial reply cannot be replayed, so a
/// timeout, write failure or exhausted queue ends this connection.
final class SocketWriter: Sendable {
    final class Identity: Sendable {}
    let identity = Identity()

    private static let logger = Logger(subsystem: "com.mcmonad.core", category: "SocketServer")
    private let handle: FileHandle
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

    init(_ handle: FileHandle) { self.handle = handle }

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
            if let code = write(line, by: deadline), disconnect() {
                Self.logger.warning("Writing \(line.count) bytes to client failed (errno \(code)); reconnect required")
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
        if wasOpen { shutdown(handle.fileDescriptor, SHUT_RDWR) }
        return wasOpen
    }

    /// A per-syscall timeout would restart on every partial write. Use one
    /// monotonic deadline for the whole line, including queueing time.
    private func write(_ line: Data, by deadline: DispatchTime) -> Int32? {
        let fd = handle.fileDescriptor
        return line.withUnsafeBytes { bytes -> Int32? in
            guard let start = bytes.baseAddress else { return nil }
            var sent = 0
            while sent < bytes.count {
                let now = DispatchTime.now()
                guard now < deadline else { return ETIMEDOUT }
                let n = Darwin.write(fd, start + sent, bytes.count - sent)
                if n > 0 { sent += n; continue }
                if n == 0 { return EPIPE }
                if errno == EINTR { continue }
                guard errno == EAGAIN || errno == EWOULDBLOCK else { return errno }

                let nanos = deadline.uptimeNanoseconds - now.uptimeNanoseconds
                let millis = Int32((nanos + 999_999) / 1_000_000)
                var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&pollFD, 1, millis)
                if ready == 0 { return ETIMEDOUT }
                if ready < 0 && errno != EINTR { return errno }
            }
            return nil
        }
    }
}
