import Foundation
import MCLinkWire
import MCWindowModel
import MCWindowServer
import os

/// Use the actual peer, never a PID, executable or workspace supplied by
/// the client. Ancestry and names are observations for the notice only.
private struct WorkspaceSender {
    let pids: [pid_t]
    let binary: String

    init?(_ fd: Int32) {
        var token = audit_token_t()
        var pid: pid_t = 0
        var tokenSize = socklen_t(MemoryLayout.size(ofValue: token))
        var pidSize = socklen_t(MemoryLayout.size(ofValue: pid))
        guard LocalListener.sameUser(fd),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
              tokenSize == MemoryLayout<audit_token_t>.size,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0,
              pidSize == MemoryLayout<pid_t>.size, pid > 1
        else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        func executable(_ peer: pid_t) -> String? {
            let size = UInt32(path.count)
            let n = peer == pid ? proc_pidpath_audittoken(&token, &path, size)
                                : proc_pidpath(peer, &path, size)
            guard n > 0 else { return nil }
            return (String(decoding: path.prefix(Int(n)).map { UInt8(bitPattern: $0) },
                           as: UTF8.self) as NSString).lastPathComponent
        }
        guard let name = executable(pid) else { return nil }
        let chain = ancestry(of: pid)
        guard executable(pid) == name else { return nil }
        pids = chain
        // A terminal invokes the CLI through a shell. Name its launcher
        // if one can be traced, and otherwise name the peer itself.
        let shells = ["sh", "zsh", "bash", "fish", "login", "env"]
        binary = name == "mcmonadctl"
            ? chain.dropFirst().lazy.compactMap(executable).first { !shells.contains($0) } ?? name
            : name
    }
}

/// One reply per connection. Only the daemon issues correlation IDs.
/// A tardy or duplicate response cannot satisfy another caller.
package final class WorkspaceControl: Sendable {
    package struct Placement: Sendable {
        package let sender: String
        package let from: String?
        package let to: String
    }

    private struct Waiting: Sendable {
        let binary: String
        let ready = DispatchSemaphore(value: 0)
        var result: Data?
    }
    private let waiting = OSAllocatedUnfairLock(initialState: [UUID: Waiting]())

    private enum Failure: String {
        case invalid = "InvalidRequest", peer = "UnverifiedPeer", busy = "Busy", unknown = "Unconfirmed"
        var data: Data {
            let message: String
            switch self {
            case .invalid: message = "Invalid workspace request. Nothing changed. Check the v1 command and size."
            case .peer: message = "Could not identify the sender. Nothing changed. Use a direct local connection."
            case .busy: message = "Workspace control is busy. Nothing changed. Try again after other requests finish."
            case .unknown: message = "The brain did not confirm the result. A change may have taken effect. Check status before trying again."
            }
            return Data(#"{"version":1,"ok":false,"error":"\#(rawValue)","message":"\#(message)"}"#.utf8)
        }
    }

    /// Runs on a query worker. Never block the AppKit thread on the brain.
    func query(_ line: Data, fd: Int32, timeout: DispatchTimeInterval = .seconds(3),
               send: (IPCEvent) -> Void) -> Data {
        // JSONDecoder also accepts UTF-16 and UTF-32. Neither is a UTF-8 line.
        // Only a guarded shift needs more than six fields. The brain parses the operands and revision.
        guard line.count <= 4096, !line.contains(0),
              let args = try? JSONDecoder().decode([String].self, from: line),
              args.count <= 6 || (args.count == 8 && args.starts(with: ["v1", "shift"]) && args[6] == "--if-current")
        else { return Failure.invalid.data }
        guard let peer = WorkspaceSender(fd) else { return Failure.peer.data }
        let id = UUID()
        let call = Waiting(binary: peer.binary)
        let admitted = waiting.withLock { pending in
            guard pending.count < 4, pending[id] == nil else { return false }
            pending[id] = call
            return true
        }
        guard admitted else { return Failure.busy.data }
        send(.workspaceRequest(id: id, issued: Date().timeIntervalSince1970, senderPids: peer.pids, args: args))
        _ = call.ready.wait(timeout: .now() + timeout)
        return waiting.withLock { $0.removeValue(forKey: id)?.result } ?? Failure.unknown.data
    }

    /// The brain names a destination only after a confirmed cross-workspace
    /// change. Keep read-only queries, rejections and no-ops quiet.
    package func deliver(_ id: UUID, reply: String, from: String?, workspace: String?) -> Placement? {
        guard reply.utf8.count < 1024 * 1024, !reply.utf8.contains(10) else { return nil }
        let data = Data(reply.utf8)
        let call = waiting.withLock { pending -> Waiting? in
            guard let call = pending[id], call.result == nil else { return nil }
            pending[id]?.result = data
            return call
        }
        guard let call else { return nil }
        call.ready.signal()
        guard let workspace else { return nil }
        return Placement(sender: noticeComponent(call.binary), from: from.map(noticeComponent),
                         to: noticeComponent(workspace))
    }
}

/// Names can contain control characters, arrows or fake workspace labels.
private func noticeComponent(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._+-"))
    return String(raw.unicodeScalars.prefix(32).map { allowed.contains($0) ? Character($0) : "_" })
}
