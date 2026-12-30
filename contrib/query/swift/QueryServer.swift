import MCWindowModel
import MCWindowServer
import Foundation
import MCLinkWire
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "QueryServer")

/// Request: which screen (by frame) is the caller asking about.
struct WorkspaceWindowsQuery: Decodable {
    let screenFrame: FlatRect
}

/// Response: the exact window IDs on the workspace shown on that screen.
struct WorkspaceWindowsResponse: Encodable {
    let windowIds: [UInt32]
}

/// Brain replies to ignored-window attribution queries. A waiting query is
/// matched by the echoed screen frame: the first reply for its frame goes to
/// the first waiter for that frame. Replies nobody waits for are dropped.
final class IgnoredAttributionWaiters: @unchecked Sendable {
    private final class Waiter {
        let frame: CGRect
        let semaphore = DispatchSemaphore(value: 0)
        var windowIds: [UInt32]?

        init(frame: CGRect) { self.frame = frame }
    }

    private let lock = NSLock()
    private var waiters: [Waiter] = []

    /// Registers a waiter for `frame`, runs `send` to ask the brain, then
    /// waits up to `timeout`. Returns the brain's ids, or nil on timeout.
    func query(frame: CGRect, timeout: DispatchTimeInterval, send: () -> Void) -> [UInt32]? {
        let waiter = Waiter(frame: frame)
        lock.lock()
        waiters.append(waiter)
        lock.unlock()

        send()
        _ = waiter.semaphore.wait(timeout: .now() + timeout)

        lock.lock()
        defer { lock.unlock() }
        waiters.removeAll { $0 === waiter }
        return waiter.windowIds
    }

    func deliver(screenFrame: CGRect, windowIds: [UInt32]) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = waiters.firstIndex(where: {
            $0.windowIds == nil && sameFrame($0.frame, screenFrame)
        }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.windowIds = windowIds
        waiter.semaphore.signal()
    }

    /// Frames from the same screen can differ by float noise after a JSON
    /// round trip; anything within half a point counts as the same.
    private func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }
}

/// One-shot snapshot queries, link handoffs and workspace control calls.
/// Unlike `SocketServer` (the persistent brain<->core channel, deliberately
/// single-client), each connection here is a single request/response that
/// then closes, so many independent short-lived clients can be served
/// without contending with each other.
package final class QueryServer: Sendable {
    package let control = WorkspaceControl()
    private let path: String
    private let send: @MainActor @Sendable (IPCEvent) -> Void
    private let readFrame: @Sendable (UInt32, Int32) -> CGRect?
    private let openLink: @MainActor @Sendable (WebLink, [Int32]) -> Bool
    private let waiters = IgnoredAttributionWaiters()
    private let latest = OSAllocatedUnfairLock<OverlaySnapshot?>(initialState: nil)

    package init(
        send: @escaping @MainActor @Sendable (IPCEvent) -> Void,
        readFrame: @escaping @Sendable (UInt32, Int32) -> CGRect?,
        openLink: @escaping @MainActor @Sendable (WebLink, [Int32]) -> Bool,
        path: String? = nil
    ) {
        self.send = send
        self.readFrame = readFrame
        self.openLink = openLink
        let configDir = NSHomeDirectory() + "/.config/mcmonad"
        self.path = path ?? (configDir + "/query.sock")
    }

    package var snapshot: OverlaySnapshot? {
        latest.withLock { $0 }
    }

    package func update(_ snapshot: OverlaySnapshot) {
        latest.withLock { $0 = snapshot }
    }

    package func deliver(screenFrame: CGRect, windowIds: [UInt32]) {
        waiters.deliver(screenFrame: screenFrame, windowIds: windowIds)
    }

    package func start() {
        let listener: LocalListener
        do {
            listener = try LocalListener(path: path, backlog: 8)
        } catch {
            logger.error("No query listener was started. \(error)")
            return
        }
        logger.info("Query server listening at \(self.path)")

        let clients = DispatchSemaphore(value: 12)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                while true {
                    let client = try listener.accept()
                    guard clients.wait(timeout: .now()) == .success else { continue }
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { clients.signal() }
                        self.serve(client)
                    }
                }
            } catch {
                logger.error("Query listener stopped. \(error)")
            }
        }
    }

    func serve(_ client: FileHandle) {
        defer { try? client.close() }
        let fd = client.fileDescriptor
        var limit = timeval(tv_sec: 1, tv_usec: 0)
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            logger.error("Could not bound the query response (errno \(errno)). Closing the connection.")
            return
        }
        guard let line = Self.readRequest(fd), var payload = response(line, fd: fd) else { return }
        payload.append(0x0A)
        do {
            try client.write(contentsOf: payload)
        } catch {
            let cause = error as NSError
            logger.debug("Query response undelivered (\(cause.domain), code \(cause.code)). No automatic retry.")
        }
    }

    private static func readRequest(_ fd: Int32) -> Data? {
        // One deadline for the whole line, including a slowly arriving prefix.
        let deadline = DispatchTime.now() + .seconds(1)
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let millis = (deadline.uptimeNanoseconds - now.uptimeNanoseconds + 999_999) / 1_000_000
            var pollFd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ret = poll(&pollFd, 1, Int32(millis))
            if ret < 0, errno == EINTR { continue }
            guard ret > 0, pollFd.revents & Int16(POLLIN) != 0 else { return nil }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            let chunk = buffer.prefix(n).prefix { $0 != 0x0A }
            guard chunk.count <= 64 * 1024 - line.count else { return nil }
            line.append(contentsOf: chunk)
            if chunk.count < n { return line }
        }
    }

    private func response(_ line: Data, fd: Int32) -> Data? {
        // Only an array can request control. Additional keys on legacy
        // object messages cannot turn a snapshot query into a command.
        if line.first(where: { $0 != 32 && $0 != 9 && $0 != 13 }) == 0x5B {
            return control.query(line, fd: fd) { event in
                Task { @MainActor [send] in send(event) }
            }
        }
        if let request = try? JSONDecoder().decode(OpenLinkRequest.self, from: line) {
            return try? JSONEncoder().encode(OpenLinkResponse(accepted: offer(request)))
        }
        guard let request = try? JSONDecoder().decode(WorkspaceWindowsQuery.self, from: line) else { return nil }
        let target = request.screenFrame.cgRect
        let windowIds = WorkspaceWindowLookup.windowIds(forScreenFrame: target, in: snapshot) {
            attributedIgnoredWindowIds(in: $0, forScreenFrame: target)
        }
        return try? JSONEncoder().encode(WorkspaceWindowsResponse(windowIds: windowIds))
    }

    /// Put a link to the router on the main thread. If that is too busy to
    /// take it within two seconds the helper opens the link itself, and the
    /// late turn finds the offer withdrawn, so no link opens twice.
    private func offer(_ request: OpenLinkRequest) -> Bool {
        guard let link = WebLink(request.openLink) else { return false }
        let state = OSAllocatedUnfairLock(initialState: (settled: false, accepted: false))
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            let mine = state.withLock { s in defer { s.settled = true }; return !s.settled }
            guard mine else { return }
            let accepted = MainActor.assumeIsolated { self.openLink(link, request.senderPids) }
            state.withLock { $0.accepted = accepted }
            answered.signal()
        }
        if answered.wait(timeout: .now() + 2) == .timedOut {
            let withdrawn = state.withLock { s in defer { s.settled = true }; return !s.settled }
            if withdrawn { return false }
            answered.wait()
        }
        return state.withLock { $0.accepted }
    }

    /// Ignored windows (doIgnore) carry no frame or workspace tag, so their
    /// screen is resolved on every query. Core only reads their live AX
    /// frames; the brain, which owns screen geometry, decides which screen
    /// each one belongs to. If the brain doesn't answer in time, the ignored
    /// windows are left out of this screen's list.
    private func attributedIgnoredWindowIds(
        in snapshot: OverlaySnapshot, forScreenFrame frame: CGRect
    ) -> [UInt32] {
        guard !snapshot.ignoredWindows.isEmpty else { return [] }
        var facts: [IgnoredAttributionFact] = []
        for ignored in snapshot.ignoredWindows {
            guard let live = readFrame(ignored.windowId, ignored.pid) else {
                logger.debug("IGNORED-QUERY: window \(ignored.windowId) pid \(ignored.pid) has no live AX frame, skipping")
                continue
            }
            facts.append(IgnoredAttributionFact(windowId: ignored.windowId, pid: ignored.pid, frame: FlatRect(live)))
        }
        let reply = waiters.query(frame: frame, timeout: .milliseconds(250)) {
            let event = IPCEvent.ignoredAttributionQuery(screenFrame: frame, windows: facts)
            Task { @MainActor [send] in send(event) }
        }
        guard let reply else {
            logger.error("IGNORED-QUERY: no brain reply within 250ms for screen \(frame.debugDescription); omitting ignored windows")
            return []
        }
        return reply
    }
}
