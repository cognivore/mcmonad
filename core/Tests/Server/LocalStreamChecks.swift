import Foundation
import MCLocalSocket
@testable import MCWindowServer
import Testing

enum LocalStreamChecks {
    private static func pair() throws -> (FileHandle, FileHandle) {
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0,
                     "Could not make a local pair for a stream check (errno \(errno)).")
        return (FileHandle(fileDescriptor: fds[0], closeOnDealloc: true),
                FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
    }

    @Test static func theConnectingEndAlsoChecksThePeer() throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent("mc-\(UUID().uuidString.prefix(8))")
        try manager.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: dir) }
        let path = dir.appendingPathComponent("links").path
        let deadline = DispatchTime.now() + .seconds(5)
        #expect(throws: LocalStream.Failure.system("connect to", ENOENT)) {
            _ = try LocalStream(connectingTo: path, by: deadline)
        }
        let listener = try LocalListener(path: path, backlog: 1)
        #expect(throws: LocalStream.Failure.system("connect to", ETIMEDOUT)) {
            _ = try LocalStream(connectingTo: path, by: .now())
        }
        let client = try LocalStream(connectingTo: path, by: deadline)
        let accepted = try listener.accept()
        let server = try LocalStream(accepted)
        let fd = accepted.fileDescriptor
        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
        var on: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        try #require(getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, &length) == 0)
        #expect(on != 0)
        try client.write(Data("one\ntwo\n".utf8), by: deadline)
        #expect(try server.firstLine(limit: 3, by: deadline) == Data("one".utf8))
        try server.write(Data("yes\n".utf8), by: deadline)
        #expect(try client.firstLine(limit: 3, by: deadline) == Data("yes".utf8))
    }

    @Test static func linesKeepTheirOwnLimitsAcrossChunksAndHalfClose() throws {
        let (reader, writer) = try pair()
        let exact = Data(repeating: 65, count: 8193)
        let deadline = DispatchTime.now() + .seconds(5)
        let dest = try LocalStream(reader)
        let done = DispatchGroup()
        done.enter()
        DispatchQueue.global().async {
            defer { done.leave() }
            do {
                try LocalStream(writer).write(exact + Data("\n\nlast\npartial".utf8), by: deadline)
                #expect(shutdown(writer.fileDescriptor, SHUT_WR) == 0)
            } catch { Issue.record(error) }
        }
        var lines: [Data] = []
        try dest.readLines(limit: exact.count, by: deadline) {
            lines.append($0)
            return true
        }
        #expect(done.wait(timeout: deadline) == .success)
        #expect(lines == [exact, Data(), Data("last".utf8)])
    }

    @Test static func malformedOrUnfinishedInputDoesNotReachTheConsumer() throws {
        let (reader, writer) = try pair()
        let dest = try LocalStream(reader)
        let source = try LocalStream(writer)
        try source.write(Data("one-too-long\n".utf8), by: .now() + .seconds(1))
        var consumed = false
        #expect(throws: LocalStream.Failure.oversized(11)) {
            try dest.readLines(limit: 11, by: .now() + .seconds(1)) { _ in
                consumed = true
                return false
            }
        }
        #expect(!consumed)
        let (incomplete, producer) = try pair()
        let waiting = try LocalStream(incomplete)
        try LocalStream(producer).write(Data("partial".utf8), by: .now() + .seconds(1))
        #expect(throws: LocalStream.Failure.system("read from", ETIMEDOUT)) {
            _ = try waiting.firstLine(limit: 64, by: .now() + .milliseconds(50))
        }
        try #require(shutdown(producer.fileDescriptor, SHUT_WR) == 0)
        #expect(try waiting.firstLine(limit: 64, by: .now() + .seconds(1)) == nil)
    }

    @Test static func writeTimeoutAndBrokenPipeAreRecoverable() throws {
        let (outgoing, receiver) = try pair()
        let writer = try LocalStream(outgoing)
        var small: Int32 = 4096
        try #require(setsockopt(outgoing.fileDescriptor, SOL_SOCKET, SO_SNDBUF, &small,
                                socklen_t(MemoryLayout<Int32>.size)) == 0)
        let stalled = Data(repeating: 0x20, count: 1 << 20)
        #expect(throws: LocalStream.Failure.system("write to", ETIMEDOUT)) {
            try writer.write(stalled, by: .now() + .milliseconds(50))
        }
        try receiver.close()

        let (sender, peer) = try pair()
        let broken = try LocalStream(sender)
        try peer.close()
        #expect(throws: LocalStream.Failure.system("write to", EPIPE)) {
            try broken.write(Data("next\n".utf8), by: .now() + .seconds(1))
        }
    }

    @Test static func errorsDoNotContainPayloadOrPath() throws {
        let invalid = "not-a-path\u{0}private"
        let reason = LocalStream.Failure.path(length: invalid.utf8.count,
                                             capacity: MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        #expect(!reason.description.contains("private"))
        #expect(throws: reason) { _ = try LocalStream(connectingTo: invalid, by: .now() + .seconds(1)) }
        let pipe = Pipe()
        #expect(!LocalStream.sameUser(pipe.fileHandleForReading.fileDescriptor))
        #expect(throws: LocalStream.Failure.system("configure", ENOTSOCK)) {
            _ = try LocalStream(pipe.fileHandleForReading)
        }
    }
}
