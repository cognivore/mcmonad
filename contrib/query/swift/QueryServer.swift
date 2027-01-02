import MCWindowModel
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
    // Each synchronous request owns its reader. A reader can remember
    // windows within a request but never passes AX handles between workers.
    package typealias ReadFrame = (UInt32, Int32) -> CGRect?
    private let frameReader: @Sendable () -> ReadFrame
    private let openLink: @MainActor @Sendable (WebLink, [Int32]) -> Bool
    private let waiters = PendingReplies<(frame: CGRect, offered: [UInt32]), [UInt32]>()
    private let latest = OSAllocatedUnfairLock<OverlaySnapshot?>(initialState: nil)

    package init(
        enqueue: @escaping @Sendable (IPCEvent) -> Void,
        frameReader: @escaping @Sendable () -> ReadFrame,
        openLink: @escaping @MainActor @Sendable (WebLink, [Int32]) -> Bool,
        path: String? = nil
    ) {
        self.enqueue = enqueue
        self.frameReader = frameReader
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
        // The brain filters facts in submission order. A reply can skip IDs
        // but cannot duplicate or reorder them. Wire 22 has no ticket to
        // distinguish two plausible replies for the same screen.
        waiters.deliver(windowIds) { frame, offered in
            var remaining = offered[...]
            return abs(frame.minX - screenFrame.minX) < 0.5 && abs(frame.minY - screenFrame.minY) < 0.5
                && abs(frame.width - screenFrame.width) < 0.5 && abs(frame.height - screenFrame.height) < 0.5
                && windowIds.count <= offered.count && windowIds.allSatisfy { id in
                    remaining = remaining.drop(while: { $0 != id })
                    return remaining.popFirst() != nil
                }
        }
    }

    package func start() {
        let clients = DispatchSemaphore(value: 12)
        LocalListener.listen(path: path, backlog: 8, name: "Query", logger: logger) { stream in
            if clients.wait(timeout: .now()) == .success {
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { clients.signal() }
                    self.serve(stream)
                }
            }
            return true
        }
    }

    func serve(_ stream: LocalStream) {
        defer { try? stream.close() }
        do {
            guard let line = try stream.firstLine(limit: 64 * 1024, by: .now() + .seconds(1)),
                  var payload = response(line, on: stream) else { return }
            payload.append(0x0A)
            try stream.write(payload, by: .now() + .seconds(1))
        } catch {
            logger.debug("Closing query connection. \(error) No automatic retry.")
        }
    }

    private func response(_ line: Data, on stream: LocalStream) -> Data? {
        // Only an array can request control. Additional keys on legacy
        // object messages cannot turn a snapshot query into a command.
        if line.first(where: { $0 != 32 && $0 != 9 && $0 != 13 }) == 0x5B {
            return control.query(line, on: stream, send: enqueue)
        }
        switch try? JSONDecoder().decode(Request.self, from: line) {
        case .link(let request):
            return try? JSONEncoder().encode(OpenLinkResponse(accepted: offer(request)))
        case .screen(let target):
            return try? JSONEncoder().encode(WorkspaceWindowsResponse(windowIds: windowIds(on: target)))
        case nil: return nil
        }
    }

    /// Either the worker withdraws the route or the main queue takes it.
    /// The queued turn retains no link once withdrawn. Once routing starts
    /// the worker must wait for its answer before suggesting a fallback.
    func offer(_ request: OpenLinkRequest, until deadline: DispatchTime = .now() + .seconds(2)) -> Bool {
        guard let link = WebLink(request.openLink) else { return false }
        let route: @MainActor @Sendable () -> Bool = { self.openLink(link, request.senderPids) }
        let state = OSAllocatedUnfairLock(initialState: (route: Optional(route), accepted: false))
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let route = state.withLock({ .now() < deadline ? $0.route.take() : nil }) else { return }
            let accepted = route()
            state.withLock { $0.accepted = accepted }
            answered.signal()
        }
        if answered.wait(timeout: deadline) == .timedOut {
            if state.withLock({ $0.route.take() }) != nil { return false }
            answered.wait()
        }
        return state.withLock { $0.accepted }
    }

    /// Match the nearest origin, keeping screen order on ties. The caller
    /// may have observed a slightly different visible frame. Only the brain
    /// can attribute ignored windows, using fresh frames from this request.
    private func windowIds(on frame: CGRect) -> [UInt32] {
        func distance(_ screen: OverlayScreenEntry) -> CGFloat {
            hypot(screen.frame.origin.x - frame.origin.x, screen.frame.origin.y - frame.origin.y)
        }
        guard let snapshot, let screen = snapshot.screens.min(by: { distance($0) < distance($1) }) else { return [] }
        let managed = screen.windows.map(\.windowId)
        guard !snapshot.ignoredWindows.isEmpty else { return managed }
        let readFrame = frameReader()
        let facts = snapshot.ignoredWindows.compactMap { ignored -> IgnoredAttributionFact? in
            guard let live = readFrame(ignored.windowId, ignored.pid) else {
                logger.debug("IGNORED-QUERY: window \(ignored.windowId) pid \(ignored.pid) has no live AX frame, skipping")
                return nil
            }
            return IgnoredAttributionFact(windowId: ignored.windowId, pid: ignored.pid, frame: FlatRect(live))
        }
        guard !facts.isEmpty else { return managed }
        let outcome = waiters.query((frame, facts.map(\.windowId)), timeout: .milliseconds(250)) {
            enqueue(.ignoredAttributionQuery(screenFrame: frame, windows: facts))
        }
        guard case .received(let reply) = outcome else {
            logger.error("IGNORED-QUERY: no brain reply within 250ms for screen \(frame.debugDescription); omitting ignored windows")
            return managed
        }
        return managed + reply
    }
}
