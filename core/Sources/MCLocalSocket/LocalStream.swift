import Foundation

/// A nonblocking UNIX stream owns its file handle. The listener and the
/// connecting client check the peer before handing data to a protocol.
/// Authorization for a particular request still belongs to that protocol.
package struct LocalStream: Sendable {
    package enum Failure: Error, Equatable, CustomStringConvertible {
        case path(length: Int, capacity: Int)
        case occupied
        case peer
        case oversized(Int)
        case system(String, Int32)

        package var description: String {
            switch self {
            case .path(let length, let capacity):
                return "A local socket needs a nonempty path without NULs and fewer than \(capacity) bytes. Received \(length) bytes."
            case .occupied:
                return "The requested path does not contain a socket owned by this user. It was left untouched."
            case .peer:
                return "The local socket did not confirm a peer owned by this user. No data was sent."
            case .oversized(let limit):
                return "A local socket line exceeds the \(limit)-byte limit. The connection will close."
            case .system(let operation, let code):
                return "Could not \(operation) the local socket (errno \(code))."
            }
        }
    }

    /// Validate before touching a filesystem entry. Keep the concrete
    /// address alive only for the bind or connect operation.
    static func withSocket<T>(
        at path: String, _ configure: (FileHandle, UnsafePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !path.isEmpty, !path.utf8.contains(0), path.utf8.count < capacity else {
            throw Failure.path(length: path.utf8.count, capacity: capacity)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.system("create", errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Failure.system("configure", errno) }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try configure(handle, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func sameUser(_ fd: Int32) -> Bool {
        var uid = uid_t.max, gid = gid_t.max
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    private let handle: FileHandle
    var fd: Int32 { handle.fileDescriptor }

    // Darwin may block a stream write even with MSG_DONTWAIT. Waiting
    // belongs in poll so a partial operation never resets its deadline.
    init(_ handle: FileHandle) throws {
        self.handle = handle
        var on: Int32 = 1
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { throw Failure.system("inspect", errno) }
        let descriptor = fcntl(fd, F_GETFD)
        guard descriptor >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, descriptor | FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0
        else { throw Failure.system("configure", errno) }
    }

    package init(connectingTo path: String, by deadline: DispatchTime) throws {
        guard DispatchTime.now() < deadline else { throw Failure.system("connect to", ETIMEDOUT) }
        self = try Self.withSocket(at: path) { handle, address, length in
            let stream = try Self(handle)
            if Darwin.connect(stream.fd, address, length) != 0 {
                let code = errno
                guard code == EINPROGRESS || code == EINTR else { throw Failure.system("connect to", code) }
                try stream.wait(for: POLLOUT, by: deadline, operation: "connect to")
                var pending: Int32 = 0
                var size = socklen_t(MemoryLayout.size(ofValue: pending))
                guard getsockopt(stream.fd, SOL_SOCKET, SO_ERROR, &pending, &size) == 0 else {
                    throw Failure.system("verify connection to", errno)
                }
                guard pending == 0 else { throw Failure.system("connect to", pending) }
            }
            guard Self.sameUser(stream.fd) else { throw Failure.peer }
            return stream
        }
    }

    /// Recheck the sender when a request needs process attribution.
    /// A client cannot supply either part of this observation.
    package func peerProcess() -> (audit_token_t, pid_t)? {
        var token = audit_token_t()
        var pid: pid_t = 0
        var tokenSize = socklen_t(MemoryLayout.size(ofValue: token))
        var pidSize = socklen_t(MemoryLayout.size(ofValue: pid))
        guard Self.sameUser(fd),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
              tokenSize == MemoryLayout<audit_token_t>.size,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0,
              pidSize == MemoryLayout<pid_t>.size, pid > 1
        else { return nil }
        return (token, pid)
    }

    /// Interrupt concurrent I/O without releasing the descriptor.
    package func disconnect() { shutdown(fd, SHUT_RDWR) }

    /// The sole owner of a one-shot connection closes it after its last
    /// write. The peer must see EOF even if a work item retains the stream.
    package consuming func close() throws { try handle.close() }

    private func wait(for events: Int32, by deadline: DispatchTime, operation: String) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { throw Failure.system(operation, ETIMEDOUT) }
            let nanos = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let millis = deadline == .distantFuture ? -1 : Int32(clamping: (nanos - 1) / 1_000_000 + 1)
            let result = poll(&descriptor, 1, millis)
            // POLLHUP may accompany the final bytes. Let read drain them
            // and let the next syscall report EOF or the precise error.
            if result > 0 && DispatchTime.now() < deadline { return }
            if result < 0 && errno != EINTR { throw Failure.system(operation, errno) }
        }
    }

    // The syscall always uses a nonblocking descriptor. Only the wait may
    // sleep. Both directions charge EINTR and partial progress to the same
    // monotonic deadline. A ready descriptor can still return EAGAIN.
    private func transfer(_ operation: String, on events: Int32, by deadline: DispatchTime,
                          _ perform: () -> Int) throws -> Int {
        while DispatchTime.now() < deadline {
            let count = perform()
            if count >= 0 { return count }
            switch errno {
            case EINTR: continue
            case EAGAIN: try wait(for: events, by: deadline, operation: operation)
            default: throw Failure.system(operation, errno)
            }
        }
        throw Failure.system(operation, ETIMEDOUT)
    }

    package func write(_ data: Data, by deadline: DispatchTime) throws {
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let n = try transfer("write to", on: POLLOUT, by: deadline) {
                    Darwin.write(fd, start + sent, bytes.count - sent)
                }
                guard n > 0 else { throw Failure.system("write to", EPIPE) }
                sent += n
            }
        }
    }

    /// The callback owns one complete line, without its delimiter.
    /// Returning false ends the connection's read side after this line.
    package func readLines(limit: Int, by deadline: DispatchTime = .distantFuture,
                           consume: (Data) -> Bool) throws {
        guard limit >= 0 else { throw Failure.oversized(limit) }
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = try transfer("read from", on: POLLIN, by: deadline) {
                Darwin.read(fd, &buffer, buffer.count)
            }
            if n == 0 { return }
            var chunk = buffer.prefix(n)
            while !chunk.isEmpty {
                let end = chunk.firstIndex(of: 0x0A) ?? chunk.endIndex
                let partial = chunk[..<end]
                guard partial.count <= limit - line.count else { throw Failure.oversized(limit) }
                line.append(contentsOf: partial)
                guard end < chunk.endIndex else { break }
                guard consume(line) else { return }
                line.removeAll(keepingCapacity: false)
                chunk = chunk[(end + 1)...]
            }
        }
    }

    package func firstLine(limit: Int, by deadline: DispatchTime) throws -> Data? {
        var first: Data?
        try readLines(limit: limit, by: deadline) { line in
            first = line
            return false
        }
        return first
    }
}
