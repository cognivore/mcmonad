import MCWindowModel
import Foundation
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "SocketServer")

@MainActor
final class SocketServer {
    let path: String
    var onCommand: (@MainActor (IPCCommand) -> Void)?
    var onClientConnected: (@MainActor () -> Void)?

    private let encoder = JSONEncoder()
    private var client: SocketWriter?

    /// The Tasks started by a command inherit this identity, including
    /// across a suspension for an AX retry. They do not retain the socket.
    /// Independent notifications go to whichever client is connected now.
    @TaskLocal private static var origin: SocketWriter.Identity?

    init(path: String? = nil) {
        let configDir = NSHomeDirectory() + "/.config/mcmonad"
        self.path = path ?? (configDir + "/core.sock")
    }

    func start() {
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true
            )
        } catch {
            logger.error("Failed to create socket directory \(dir): \(error)")
            return
        }

        // Remove stale socket
        unlink(path)

        // Create socket
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logger.error("Failed to create socket: \(String(cString: strerror(errno)))")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathCopy = path
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { buf in
                _ = strncpy(buf, pathCopy, 103)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            logger.error("Failed to bind socket at \(self.path): \(String(cString: strerror(errno)))")
            close(fd)
            return
        }

        guard listen(fd, 1) == 0 else {
            logger.error("Failed to listen on socket: \(String(cString: strerror(errno)))")
            close(fd)
            return
        }

        logger.info("Socket server listening at \(self.path)")

        // Accept loop runs on a background thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { close(fd) }
            while true {
                let clientFd = accept(fd, nil, nil)
                guard clientFd >= 0 else {
                    if errno == EINTR { continue }
                    logger.error("Accept failed: \(String(cString: strerror(errno)))")
                    return
                }
                let handle = FileHandle(fileDescriptor: clientFd, closeOnDealloc: true)
                guard let self else { return }
                self.serve(handle)
            }
        }
    }

    /// The accept worker serves one client at a time. Hand off one command
    /// at a time, too: order is the order on the wire, and a busy main actor
    /// applies backpressure to the reader instead of accumulating Tasks.
    nonisolated func serve(_ handle: FileHandle) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        // Darwin can block inside send even with MSG_DONTWAIT on a UNIX
        // stream. The descriptor itself must be nonblocking so each worker
        // waits only in its own poll.
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let code = errno
            logger.error("Could not configure nonblocking IPC (errno \(code)); rejecting the connection")
            return
        }
        let connection = SocketWriter(handle)
        logger.info("Client connected")
        DispatchQueue.main.sync {
            client = connection
            Self.$origin.withValue(connection.identity) { onClientConnected?() }
        }
        Self.readLoop(handle: handle) { command in
            DispatchQueue.main.sync {
                guard connection.isOpen else { return false }
                Self.$origin.withValue(connection.identity) { onCommand?(command) }
                return connection.isOpen
            }
        }
        DispatchQueue.main.sync { client = nil }
        connection.finish()
        logger.info("Client disconnected, waiting for reconnection")
    }

    func send(_ event: IPCEvent) {
        do {
            let data = try encoder.encode(event)
            sendLine(data)
        } catch {
            let cause = error as NSError
            logger.error("Skipping an IPC event after an encoding error (\(cause.domain), code \(cause.code)); contents withheld for privacy")
        }
    }

    func sendRaw(_ data: Data) {
        sendLine(data)
    }

    // MARK: - Private

    private func sendLine(_ data: Data) {
        guard let client, Self.origin == nil || Self.origin === client.identity else { return }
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

    private nonisolated static func readLoop(
        handle: FileHandle, onCommand: (IPCCommand) -> Bool
    ) {
        let decoder = JSONDecoder()
        let fd = handle.fileDescriptor
        var line = Data()
        var buf = [UInt8](repeating: 0, count: 8192)

        while true {
            var pollFd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ret = poll(&pollFd, 1, -1)
            if ret < 0 {
                if errno == EINTR { continue }
                logger.warning("Poll error: \(String(cString: strerror(errno)))")
                break
            }
            // POLLHUP can accompany the last complete commands. Drain any
            // readable bytes before retiring this connection.
            guard pollFd.revents & Int16(POLLIN) != 0 else { break }
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                logger.warning("Read error: \(String(cString: strerror(errno)))")
                break
            }
            if n == 0 { break }

            // Search each new chunk once. Check the limit before appending,
            // including when the last byte and newline arrived together.
            var chunk = buf.prefix(n)
            while !chunk.isEmpty {
                let end = chunk.firstIndex(of: 0x0a) ?? chunk.endIndex
                let next = chunk[..<end]
                guard next.count <= maxLineBytes - line.count else {
                    logger.error("Command line exceeds \(maxLineBytes) bytes; disconnecting the client")
                    return
                }
                line.append(contentsOf: next)
                guard end < chunk.endIndex else { break }
                chunk = chunk[(end + 1)...]
                guard !line.isEmpty else { continue }
                do {
                    let command = try decoder.decode(IPCCommand.self, from: line)
                    guard onCommand(command) else { return }
                } catch {
                    // Commands include overlay snapshots with raw window
                    // titles; decoder descriptions can quote them as well.
                    logger.error("Failed to decode command (\(line.count) bytes; payload and parser details withheld for privacy)")
                }
                line.removeAll(keepingCapacity: false)
            }
        }
    }
}
