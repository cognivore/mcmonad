import MCWindowModel
import MCWindowServer
import Foundation
import MCLinkWire
import MCLocalSocket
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
        self.path = path ?? LinkPaths.socket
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
        let clients = DispatchSemaphore(value: 12)
        LocalListener.listen(path: path, backlog: 8, name: "Query", logger: logger) { client in
            if clients.wait(timeout: .now()) == .success {
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { clients.signal() }
                    self.serve(client)
                }
            }
            return true
        }
    }

    func serve(_ client: FileHandle) {
        defer { try? client.close() }
        let stream: LocalStream
        do {
            stream = try LocalStream(client)
        } catch {
            logger.error("Could not configure the query stream. \(error) Closing the connection.")
            return
        }
        do {
            guard let line = try stream.firstLine(limit: 64 * 1024, by: .now() + .seconds(1)),
                  var payload = response(line, fd: client.fileDescriptor) else { return }
            payload.append(0x0A)
            try stream.write(payload, by: .now() + .seconds(1))
        } catch {
            logger.debug("Closing query connection. \(error) No automatic retry.")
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
