import MCWindowModel
import MCWindowServer
import Foundation
import MCLinkWire
import MCLocalSocket
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "QueryServer")

/// A lookup must never be able to open a link. Unknown extensions
/// are allowed, but exactly one operation key must be present.
private enum Request: Decodable {
    case screen(CGRect)
    case link(OpenLinkRequest)

    private enum Key: String, CodingKey { case screenFrame, openLink }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        switch fields.allKeys {
        case [.screenFrame]: self = .screen(try fields.decode(FlatRect.self, forKey: .screenFrame).cgRect)
        case [.openLink]: self = .link(try OpenLinkRequest(from: decoder))
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Expected exactly one of screenFrame or openLink to choose a query operation."))
        }
    }
}

/// Response: the exact window IDs on the workspace shown on that screen.
struct WorkspaceWindowsResponse: Encodable {
    let windowIds: [UInt32]
}

/// One lock orders admission, delivery and withdrawal. Only the waiting
/// worker removes its ticket, so even a synchronous answer stays available
/// until that worker has collected it. Predicates run inside the lock. The
/// send, wait and wake-up all run outside it.
struct PendingReplies<Key: Sendable, Value: Sendable>: Sendable {
    enum Outcome { case busy, timedOut, received(Value) }

    private struct Call: Sendable {
        let key: Key
        let ready = DispatchSemaphore(value: 0)
        var reply: Value?
    }
    private let calls = OSAllocatedUnfairLock(initialState: [Call]())

    func query(_ key: Key, timeout: DispatchTimeInterval,
               admit: @Sendable ([Key]) -> Bool = { _ in true }, send: () -> Void) -> Outcome {
        let call = Call(key: key)
        let accepted = calls.withLock { pending in
            guard admit(pending.map(\.key)) else { return false }
            pending.append(call)
            return true
        }
        guard accepted else { return .busy }
        send()
        _ = call.ready.wait(timeout: .now() + timeout)
        return calls.withLock { pending in
            guard let index = pending.firstIndex(where: { $0.ready === call.ready }),
                  let reply = pending.remove(at: index).reply else { return .timedOut }
            return .received(reply)
        }
    }

    /// The oldest matching unanswered call wins. A late reply cannot
    /// overwrite a result, even if its worker has not yet been scheduled.
    @discardableResult
    func deliver(_ value: Value, matching matches: @Sendable (Key) -> Bool) -> Key? {
        let call = calls.withLock { pending -> Call? in
            guard let index = pending.firstIndex(where: { $0.reply == nil && matches($0.key) }) else { return nil }
            pending[index].reply = value
            return pending[index]
        }
        call?.ready.signal()
        return call?.key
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
    private let enqueue: @Sendable (IPCEvent) -> Void
    private let readFrame: @Sendable (UInt32, Int32) -> CGRect?
    private let openLink: @MainActor @Sendable (WebLink, [Int32]) -> Bool
    private let waiters = PendingReplies<CGRect, [UInt32]>()
    private let latest = OSAllocatedUnfairLock<OverlaySnapshot?>(initialState: nil)

    package init(
        enqueue: @escaping @Sendable (IPCEvent) -> Void,
        readFrame: @escaping @Sendable (UInt32, Int32) -> CGRect?,
        openLink: @escaping @MainActor @Sendable (WebLink, [Int32]) -> Bool,
        path: String? = nil
    ) {
        self.enqueue = enqueue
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
        // Legacy replies echo the frame. Tolerate JSON round-trip noise
        // below half a point on each component.
        waiters.deliver(windowIds) { frame in
            abs(frame.minX - screenFrame.minX) < 0.5 && abs(frame.minY - screenFrame.minY) < 0.5
                && abs(frame.width - screenFrame.width) < 0.5 && abs(frame.height - screenFrame.height) < 0.5
        }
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
            return control.query(line, fd: fd, send: enqueue)
        }
        switch try? JSONDecoder().decode(Request.self, from: line) {
        case .link(let request):
            return try? JSONEncoder().encode(OpenLinkResponse(accepted: offer(request)))
        case .screen(let target):
            let ids = WorkspaceWindowLookup.windowIds(forScreenFrame: target, in: snapshot) {
                attributedIgnoredWindowIds(in: $0, forScreenFrame: target)
            }
            return try? JSONEncoder().encode(WorkspaceWindowsResponse(windowIds: ids))
        case nil: return nil
        }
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
        let facts = snapshot.ignoredWindows.compactMap { ignored -> IgnoredAttributionFact? in
            guard let live = readFrame(ignored.windowId, ignored.pid) else {
                logger.debug("IGNORED-QUERY: window \(ignored.windowId) pid \(ignored.pid) has no live AX frame, skipping")
                return nil
            }
            return IgnoredAttributionFact(windowId: ignored.windowId, pid: ignored.pid, frame: FlatRect(live))
        }
        guard !facts.isEmpty else { return [] }
        let outcome = waiters.query(frame, timeout: .milliseconds(250)) {
            enqueue(.ignoredAttributionQuery(screenFrame: frame, windows: facts))
        }
        guard case .received(let reply) = outcome else {
            logger.error("IGNORED-QUERY: no brain reply within 250ms for screen \(frame.debugDescription); omitting ignored windows")
            return []
        }
        return reply
    }
}
