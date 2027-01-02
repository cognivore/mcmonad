import Foundation
import os

/// Both IPC endpoints belong to the login user. Check the peer on each
/// accepted descriptor before either protocol reads a single client byte.
package final class LocalListener: Sendable {
    private let handle: FileHandle

    typealias Failure = LocalStream.Failure

    init(path: String, backlog: Int32) throws {
        handle = try LocalStream.withSocket(at: path) { handle, address, length in
            let directory = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            var prior = stat()
            if lstat(path, &prior) == 0 {
                guard prior.st_mode & S_IFMT == S_IFSOCK, prior.st_uid == geteuid() else { throw Failure.occupied }
                guard unlink(path) == 0 else { throw Failure.system("remove", errno) }
            } else if errno != ENOENT {
                throw Failure.system("inspect", errno)
            }

            let fd = handle.fileDescriptor
            guard bind(fd, address, length) == 0 else { throw Failure.system("bind", errno) }
            guard chmod(path, 0o600) == 0 else { throw Failure.system("restrict access to", errno) }
            guard Darwin.listen(fd, backlog) == 0 else { throw Failure.system("listen on", errno) }
            return handle
        }
    }

    /// One accept loop per endpoint. The brain is served inline. The query
    /// endpoint admits a bounded number of one-shot workers. Returning false
    /// retires the listener when its owner is gone.
    package static func listen(path: String, backlog: Int32, name: String, logger: Logger,
                               acceptClient: @escaping @Sendable (LocalStream) -> Bool) {
        let listener: LocalListener
        do {
            listener = try LocalListener(path: path, backlog: backlog)
        } catch {
            logger.error("No \(name) listener was started. \(error)")
            return
        }
        logger.info("\(name) server listening at \(path)")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                while true {
                    let stream = try listener.accept { error in
                        logger.error("Could not configure an accepted \(name) stream. \(error) Closing the connection.")
                    }
                    guard acceptClient(stream) else { return }
                }
            } catch {
                logger.error("\(name) listener stopped. \(error)")
            }
        }
    }

    func accept(configure: (FileHandle) throws -> LocalStream = LocalStream.init,
                onClientFailure: (any Error) -> Void) throws -> LocalStream {
        while true {
            let client = Darwin.accept(handle.fileDescriptor, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                throw Failure.system("accept a connection on", errno)
            }
            guard LocalStream.sameUser(client) else {
                close(client)
                continue
            }
            let accepted = FileHandle(fileDescriptor: client, closeOnDealloc: true)
            do {
                return try configure(accepted)
            } catch {
                try? accepted.close()
                onClientFailure(error)
            }
        }
    }
}
