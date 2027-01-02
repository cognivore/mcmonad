import MCWindowModel
import Foundation
import MCLocalSocket
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "SocketServer")

@MainActor
final class SocketServer {
    let path: String
    var onCommand: (@MainActor (IPCCommand) -> Void)?
    var onClientConnected: (@MainActor () -> Void)?
    var onClientDisconnected: (@MainActor () -> Void)?

    private let encoder = JSONEncoder()
    private var client: SocketWriter?

    /// The Tasks started by a command inherit this identity, including
    /// across a suspension for an AX retry. They do not retain the socket.
    /// Independent notifications go to whichever client is connected now.
    @TaskLocal private static var origin: SocketWriter.Identity?

    private var destination: SocketWriter? {
        guard let client, Self.origin == nil || Self.origin === client.identity else { return nil }
        return client
    }

    /// Check before resuming the command's effects, not only its reply.
    var isCurrent: Bool { destination?.isOpen == true }

    init(path: String? = nil) {
        let configDir = NSHomeDirectory() + "/.config/mcmonad"
        self.path = path ?? (configDir + "/core.sock")
    }

    func start() {
        LocalListener.listen(path: path, backlog: 1, name: "Socket", logger: logger) { [weak self] handle in
            guard let self else { return false }
            self.serve(handle)
            return true
        }
    }

    /// The accept worker serves one client at a time. Hand off one command
    /// at a time, too: order is the order on the wire, and a busy main actor
    /// applies backpressure to the reader instead of accumulating Tasks.
    nonisolated func serve(_ handle: FileHandle) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        do {
            let stream = try LocalStream(handle)
            let connection = SocketWriter(stream)
            logger.info("Client connected")
            DispatchQueue.main.sync {
                client = connection
                Self.$origin.withValue(connection.identity) { onClientConnected?() }
            }
            defer {
                DispatchQueue.main.sync {
                    client = nil
                    onClientDisconnected?()
                }
                connection.finish()
                logger.info("Client disconnected, waiting for reconnection")
            }
            let decoder = JSONDecoder()
            try stream.readLines(limit: Self.maxLineBytes) { line in
                guard !line.isEmpty else { return true }
                // A decoder error can include raw window titles.
                guard let command = try? decoder.decode(IPCCommand.self, from: line) else {
                    logger.error("Failed to decode command (\(line.count) bytes; payload and parser details withheld for privacy)")
                    return true
                }
                return DispatchQueue.main.sync {
                    guard connection.isOpen else { return false }
                    Self.$origin.withValue(connection.identity) { onCommand?(command) }
                    return connection.isOpen
                }
            }
        } catch {
            logger.error("Stopping command input. \(error)")
        }
    }

    func send(_ event: IPCEvent) {
        do {
            let data = try encoder.encode(event)
            sendRaw(data)
        } catch {
            let cause = error as NSError
            logger.error("Skipping an IPC event after an encoding error (\(cause.domain), code \(cause.code)); contents withheld for privacy")
        }
    }

    func sendRaw(_ data: Data) {
        guard let client = destination else { return }
        var payload = data
        payload.append(0x0A) // newline
        client.enqueue(payload)
    }

    /// Includes time queued behind earlier writes to a stalled brain.
    nonisolated static let writeTimeoutSeconds = 2

    /// The longest command line accepted from the brain. The largest real
    /// command is an overlay snapshot of every window; this is orders of
    /// magnitude above that and exists so a peer that never sends a
    /// newline cannot grow the buffer without limit.
    nonisolated static let maxLineBytes = 8 * 1024 * 1024
}
