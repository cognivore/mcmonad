import Foundation

/// A finite helper invocation. Failure records contain no arguments or payloads.
/// One worker owns every pipe until exit, cancellation or the absolute deadline.
package struct Helper: Sendable {
    package struct Exit: Sendable {
        package enum Status: Equatable, Sendable, CustomStringConvertible {
            case exited(Int32)
            case signalled(Int32)

            package var description: String {
                switch self {
                case .exited(let code): "exited with status \(code)"
                case .signalled(let signal): "was stopped by signal \(signal)"
                }
            }
        }

        package let status: Status
        package let stdout: Data
        package let stderr: Data
    }

    package enum Failure: Error, Equatable, LocalizedError {
        case expired, cancelled
        case launch(Int32), close(String, Int)
        case io(String, Int32)
        case tooLarge(Int)

        package var errorDescription: String? {
            switch self {
            case .expired: "The helper did not finish in time. Its work may have taken effect."
            case .cancelled: "The helper request was cancelled. Check the result before retrying."
            case .launch(let code): "The helper could not start (errno \(code)). Check the program and its working directory."
            case .close(let domain, let code): "Could not close the helper pipe (\(domain), code \(code)). Check the result before retrying."
            case .io(let operation, let code): "Could not \(operation) the helper pipe (errno \(code)). Check the result before trying again."
            case .tooLarge(let limit): "The helper exceeded its \(limit)-byte reply limit. Its answer was discarded. Check the result before retrying."
            }
        }
    }

    package enum Completion<Answer: Sendable>: Sendable {
        case answered(Answer)
        case exited(Exit)
    }

    package static let killGrace: TimeInterval = 2
    private let executable: String
    private let arguments: [String]
    private let directory: URL?
    private let environment: [String: String]?
    private let input: Data?
    private let diagnostics: Bool
    private let limit: Int
    private static let diagnosticLimit = 64 * 1024

    package init(_ executable: String, _ arguments: [String], directory: URL? = nil,
                 environment: [String: String]? = nil, input: Data? = nil,
                 diagnostics: Bool = false, limit: Int = 16 * 1024 * 1024) {
        self.executable = executable
        self.arguments = arguments
        self.directory = directory
        self.environment = environment
        self.input = input
        self.diagnostics = diagnostics
        self.limit = limit
    }

    package func run(timeout: TimeInterval, permits: @escaping @Sendable () -> Bool = { true }) async throws(Failure) -> Exit {
        let result: Completion<Never> = try await perform(timeout, permits: permits, state: (), read: nil)
        switch result { case .exited(let exit): return exit }
    }

    /// The reducer sees complete lines in order on one worker. A terminal
    /// value stops the CLI, including one which keeps stdout open afterwards.
    package func perform<State: Sendable, Answer: Sendable>(
        _ timeout: TimeInterval, permits: @escaping @Sendable () -> Bool, state: State,
        read: (@Sendable (inout State, Data) -> Answer?)?
    ) async throws(Failure) -> Completion<Answer> {
        guard timeout.isFinite, timeout > 0 else { throw Failure.expired }
        let cancel = Pipe()
        let deadline = DispatchTime.now() + timeout
        let completed: Result<Completion<Answer>, Failure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result { () throws(Failure) in
                        try execute(until: deadline, cancel: cancel, permits: permits, state: state, read: read)
                    })
                }
            }
        } onCancel: { try? cancel.fileHandleForWriting.close() }
        return try completed.get()
    }

    /// One group per command. Do not inherit McMonad's ignored signals,
    /// its sockets, or another command's pipes.
    private func spawn(input: FileHandle?, output: FileHandle, error: FileHandle?) throws(Failure) -> pid_t {
        func check(_ code: Int32) throws(Failure) {
            if code != 0 { throw .launch(code) }
        }
        var attrs: posix_spawnattr_t?, actions: posix_spawn_file_actions_t?
        try check(posix_spawnattr_init(&attrs))
        defer { posix_spawnattr_destroy(&attrs) }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        try check(posix_spawnattr_setflags(&attrs, Int16(flags)))
        try check(posix_spawnattr_setpgroup(&attrs, 0))
        var signals = sigset_t()
        try check(posix_spawnattr_setsigmask(&attrs, &signals))
        for sig in [SIGINT, SIGTERM, SIGPIPE] { sigaddset(&signals, sig) }
        try check(posix_spawnattr_setsigdefault(&attrs, &signals))
        if let directory {
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addchdir(&actions, directory.path))
            } else {
                try check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
            }
            #else
            try check(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
            #endif
        }
        for (i, end) in [input, output, error].enumerated() {
            if let end {
                guard end.fileDescriptor > 2 else { throw .launch(EBADF) }
                try check(posix_spawn_file_actions_adddup2(&actions, end.fileDescriptor, Int32(i)))
            } else {
                try check(posix_spawn_file_actions_addopen(&actions, Int32(i), "/dev/null", O_RDWR, 0))
            }
        }
        let env = (environment ?? ProcessInfo.processInfo.environment).map { $0 + "=" + $1 }
        let words = [executable] + arguments
        guard executable.hasPrefix("/"), !words.contains(where: { $0.utf8.contains(0) }),
              !env.contains(where: { $0.utf8.contains(0) }) else { throw .launch(EINVAL) }
        var argv = words.map { strdup($0) } + [nil]
        var envp = env.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { throw .launch(ENOMEM) }
        var pid: pid_t = -1
        try check(posix_spawn(&pid, executable, &actions, &attrs, &argv, &envp))
        return pid
    }

    private static func wait(_ pid: pid_t, _ options: Int32) -> siginfo_t? {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | options) == -1 {
            if errno != EINTR { return nil }
        }
        return info
    }

    /// The group leader stays waitable until the last signal. Its PID
    /// cannot be reassigned to an unrelated process during the grace period.
    private static func stop(_ pid: pid_t) {
        guard wait(pid, WNOHANG | WNOWAIT) != nil else { return }
        kill(-pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
            guard wait(pid, WNOHANG | WNOWAIT) != nil else { return }
            kill(-pid, SIGKILL)
            _ = wait(pid, 0)
        }
    }

    private func execute<State, Answer>(
        until deadline: DispatchTime, cancel: Pipe, permits: () -> Bool, state initial: State,
        read: ((inout State, Data) -> Answer?)?
    ) throws(Failure) -> Completion<Answer> {
        let stdin = input.map { _ in Pipe() }, stdout = Pipe(), stderr = diagnostics ? Pipe() : nil
        let exit = Pipe()
        // The descriptors below borrow these pipe ends. They are never
        // closed by a different reader thread during a poll.
        defer { withExtendedLifetime((cancel, exit, stdin, stdout, stderr)) {} }

        var fds: [pollfd] = []
        func watch(_ end: FileHandle?, _ events: Int32 = POLLIN) -> Int {
            let slot = fds.count
            fds.append(pollfd(fd: end?.fileDescriptor ?? -1, events: Int16(events), revents: 0))
            return slot
        }
        let cancelFD = watch(cancel.fileHandleForReading)
        let exitFD = watch(exit.fileHandleForReading)
        let writer = stdin?.fileHandleForWriting
        let sendFD = watch(writer, POLLOUT)
        let outFD = watch(stdout.fileHandleForReading), errFD = watch(stderr?.fileHandleForReading)
        for fd in [sendFD, outFD, errFD].map({ fds[$0].fd }) where fd >= 0 {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fd != writer?.fileDescriptor || fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
                throw Failure.io("configure", errno)
            }
        }
        var check = fds[cancelFD]
        guard poll(&check, 1, 0) >= 0 else { throw Failure.io("check", errno) }
        guard check.revents == 0, permits() else { throw Failure.cancelled }
        guard DispatchTime.now() < deadline else { throw Failure.expired }
        let pid = try spawn(input: stdin?.fileHandleForReading, output: stdout.fileHandleForWriting,
                            error: stderr?.fileHandleForWriting)
        func close(_ ends: FileHandle?...) throws(Failure) {
            do {
                for end in ends { try end?.close() }
            } catch {
                let cause = error as NSError
                throw .close(cause.domain, cause.code)
            }
        }
        var reaped = false
        defer { if !reaped { Self.stop(pid) } }
        try close(stdin?.fileHandleForReading, stdout.fileHandleForWriting, stderr?.fileHandleForWriting)
        let completion = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        completion.setEventHandler { try? exit.fileHandleForWriting.close() }
        completion.activate()
        defer { completion.cancel() }

        var state = initial
        var end = deadline, sent = 0, count = 0
        var out = Data(), err = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        while fds[exitFD].fd >= 0 || fds[outFD].fd >= 0 || fds[errFD].fd >= 0 {
            let now = DispatchTime.now()
            guard now < end else { throw Failure.expired }
            let wait = Int32(clamping: (end.uptimeNanoseconds - now.uptimeNanoseconds - 1) / 1_000_000 + 1)
            let n = poll(&fds, nfds_t(fds.count), wait)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw Failure.io("poll", errno) }
            guard fds[cancelFD].revents == 0 else { throw Failure.cancelled }
            guard DispatchTime.now() < end else { throw Failure.expired }
            if fds[exitFD].revents != 0 {
                fds[exitFD].fd = -1
                end = min(end, .now() + .seconds(5))
            }
            if fds[sendFD].revents != 0, let input {
                guard permits() else { throw Failure.cancelled }
                let wrote = input.withUnsafeBytes { bytes in
                    Darwin.write(fds[sendFD].fd, bytes.baseAddress?.advanced(by: sent), min(bytes.count - sent, 64 * 1024))
                }
                if wrote < 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    guard errno == EPIPE else { throw Failure.io("write to", errno) }
                }
                sent += max(wrote, 0)
                if wrote <= 0 || sent == input.count {
                    try close(writer)
                    fds[sendFD].fd = -1
                }
            }
            for channel in [outFD, errFD] where fds[channel].revents != 0 {
                let n = Darwin.read(fds[channel].fd, &buffer, buffer.count)
                if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard n >= 0 else { throw Failure.io("read from", errno) }
                if n == 0 {
                    fds[channel].fd = -1
                    if channel == outFD, !out.isEmpty, let answer = read?(&state, out) { return .answered(answer) }
                    continue
                }
                if channel == errFD {
                    err.append(contentsOf: buffer.prefix(n))
                    if err.count > Self.diagnosticLimit { err.removeFirst(err.count - Self.diagnosticLimit) }
                    continue
                }
                guard n <= limit - count else { throw Failure.tooLarge(limit) }
                count += n
                guard let read else { out.append(contentsOf: buffer.prefix(n)); continue }
                var chunk = buffer.prefix(n)
                while let newline = chunk.firstIndex(of: 10) {
                    out.append(contentsOf: chunk[..<newline])
                    if let answer = read(&state, out) { return .answered(answer) }
                    out = Data()
                    chunk = chunk[(newline + 1)...]
                }
                out.append(contentsOf: chunk)
            }
        }
        guard let status = Self.wait(pid, 0) else { throw Failure.io("collect", errno) }
        reaped = true
        let reason: Exit.Status = status.si_code == CLD_EXITED ? .exited(status.si_status) : .signalled(status.si_status)
        return .exited(Exit(status: reason, stdout: out, stderr: err))
    }
}
