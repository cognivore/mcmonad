import Foundation
import MCWindowModel

/// Owners of the windows already offered to the brain, including windows
/// ignored by a user hook. AX observes each owning application exactly once.
struct ManagedWindows {
    enum Tracking: Equatable {
        case start(pid_t), stop(pid_t)
    }

    enum Check { case activation, sweep }
    enum Retirement: String { case gone, replaced, hidden }

    private var owners: [UInt32: pid_t] = [:]
    private var counts: [pid_t: Int] = [:]
    private var misses: [UInt32: Int] = [:]

    var ids: [UInt32] { Array(owners.keys) }
    subscript(_ id: UInt32) -> pid_t? { owners[id] }

    /// Changing owners also retires the previous owner's observation.
    func target(_ id: UInt32) -> WindowTarget? {
        owners[id].flatMap { WindowTarget(observed: (id, $0)) }
    }

    mutating func setOwner(_ owner: pid_t?, for id: UInt32) -> [Tracking] {
        guard owner != owners[id] else { return [] }
        var actions: [Tracking] = []
        misses[id] = nil
        if let old = owners[id] {
            counts[old, default: 0] -= 1
            if counts[old] == 0 {
                counts[old] = nil
                actions.append(.stop(old))
            }
        }
        owners[id] = owner
        if let owner {
            if counts[owner] == nil { actions.append(.start(owner)) }
            counts[owner, default: 0] += 1
        }
        return actions
    }

    /// A fullscreen transition can temporarily clear the visibility flags.
    /// Require five consecutive two-second sweeps before retiring a hidden
    /// panel. Front-app notifications cannot advance that clock. Probe AX
    /// only if a window could be one of our own parked tiles.
    mutating func retirement(
        of id: UInt32, after observation: SkyLightQuery.Observation,
        during check: Check, isParked: (pid_t) -> Bool
    ) -> Retirement? {
        guard let pid = owners[id] else { return nil }
        switch observation {
        case .unavailable:
            if check == .sweep { misses[id] = nil }
        case .gone:
            return .gone
        case .present(let record):
            guard record.windowId == id else { return nil }
            guard record.pid == pid else { return .replaced }
            if record.isDocument {
                misses[id] = nil
            } else if check == .sweep {
                if isParked(pid) {
                    misses[id] = nil
                } else {
                    misses[id, default: 0] += 1
                    if misses[id] == 5 { return .hidden }
                }
            }
        }
        return nil
    }
}
