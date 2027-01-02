import Foundation
@testable import MCLocalSocket
@testable import MCWindowServer

/// Both endpoints are anonymous AF_UNIX streams. No daemon, pathname, or
/// machine-wide signal disposition participates in these histories.
final class SocketPeer: Sendable {
    private let handle: FileHandle
    private let stopped = DispatchGroup()

    struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ operation: String, _ code: Int32) {
            description = "A synthetic peer could not \(operation) (errno \(code))."
        }
    }

    init(_ server: SocketServer, sendBuffer: Int32? = nil) throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw Failure("create a local stream pair", errno)
        }
        self.handle = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let client = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        for fd in fds {
            var suppress: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Failure("suppress broken-pipe signals", errno)
            }
        }
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            guard setsockopt(fds[0], SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw Failure("bound a socket wait", errno)
            }
        }
        if var sendBuffer {
            guard setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Failure("limit the outgoing socket buffer", errno)
            }
        }
        let stream = try LocalStream(client)
        DispatchQueue.global(qos: .userInitiated).async(group: stopped) {
            server.serve(stream)
        }
    }

    deinit { shutdown(handle.fileDescriptor, SHUT_RDWR) }

    func write(_ bytes: Data) async throws {
        try await Self.background { [handle] in try handle.write(contentsOf: bytes) }
    }

    func read() async throws -> String {
        try await Self.background { [handle] in
            var bytes: [UInt8] = []
            while bytes.count < 256 {
                var byte: UInt8 = 0
                let n = Darwin.read(handle.fileDescriptor, &byte, 1)
                if n < 0, errno == EINTR { continue }
                guard n == 1 else {
                    throw Failure("read a complete reply", n == 0 ? ENOTCONN : errno)
                }
                if byte == 0x0a { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
            throw Failure("read a reply within the fixture's 256-byte limit", EMSGSIZE)
        }
    }

    func read(count: Int) async throws -> Data {
        try await Self.background { [handle] in
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < count {
                    let n = Darwin.read(handle.fileDescriptor, base + offset, count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else {
                        throw Failure("read all bytes of a long reply", n == 0 ? ENOTCONN : errno)
                    }
                    offset += n
                }
            }
            return data
        }
    }

    func close() async throws {
        shutdown(handle.fileDescriptor, SHUT_RDWR)
        try await waitForDisconnect()
    }

    func finishSending() throws {
        guard shutdown(handle.fileDescriptor, SHUT_WR) == 0 else {
            throw Failure("close the request side of the stream", errno)
        }
    }

    func waitForDisconnect() async throws {
        try await Self.background { [stopped] in
            guard stopped.wait(timeout: .now() + 5) == .success else {
                throw Failure("observe the end of service within five seconds", ETIMEDOUT)
            }
        }
    }

    /// The server hands commands to the main thread. Waiting there for a
    /// reply would deadlock the very callback whose order the test observes.
    private static func background<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}
