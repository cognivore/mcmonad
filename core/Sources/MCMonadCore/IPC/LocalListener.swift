import Foundation

/// Both IPC endpoints belong to the login user. Check the peer on each
/// accepted descriptor before either protocol reads a single client byte.
package final class LocalListener: Sendable {
    private let fd: Int32

    enum Failure: Error, Equatable, CustomStringConvertible {
        case path(length: Int, capacity: Int)
        case occupied
        case system(String, Int32)

        var description: String {
            switch self {
            case .path(let length, let capacity):
                return "A local socket needs a nonempty path without NULs and fewer than \(capacity) bytes. Received \(length) bytes."
            case .occupied:
                return "The requested path does not contain a socket owned by this user. It was left untouched."
            case .system(let operation, let code):
                return "Could not \(operation) the local socket (errno \(code))."
            }
        }
    }

    package init(path: String, backlog: Int32) throws {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !path.isEmpty, !path.utf8.contains(0), path.utf8.count < capacity else {
            throw Failure.path(length: path.utf8.count, capacity: capacity)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var prior = stat()
        if lstat(path, &prior) == 0 {
            guard prior.st_mode & S_IFMT == S_IFSOCK, prior.st_uid == geteuid() else { throw Failure.occupied }
            guard unlink(path) == 0 else { throw Failure.system("remove", errno) }
        } else if errno != ENOENT {
            throw Failure.system("inspect", errno)
        }

        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failure.system("create", errno) }
        do {
            try withUnsafePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    guard bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
                        throw Failure.system("bind", errno)
                    }
                }
            }
            guard chmod(path, 0o600) == 0 else { throw Failure.system("restrict access to", errno) }
            guard listen(socket, backlog) == 0 else { throw Failure.system("listen on", errno) }
            fd = socket
        } catch {
            close(socket)
            throw error
        }
    }

    deinit { close(fd) }

    package static func sameUser(_ client: Int32) -> Bool {
        var uid = uid_t.max
        var gid = gid_t.max
        return getpeereid(client, &uid, &gid) == 0 && uid == geteuid()
    }

    package func accept() throws -> FileHandle {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                throw Failure.system("accept a connection on", errno)
            }
            guard Self.sameUser(client) else {
                close(client)
                continue
            }
            return FileHandle(fileDescriptor: client, closeOnDealloc: true)
        }
    }
}
