import Foundation
import MCWindowModel

/// AX observes each owning application once, including windows ignored
/// by user hooks. Tracking survives a brain restart. Delivery does not.
struct ManagedWindows {
    enum Tracking: Equatable {
        case start(pid_t), stop(pid_t)
    }

    enum Check { case activation, sweep }
    enum Retirement: String { case gone, replaced, hidden }

    private struct Owner {
        let pid: pid_t
        var reported = true
        var hiddenSweeps = 0
    }

    private var owners: [UInt32: Owner] = [:]
    private var counts: [pid_t: Int] = [:]

    var ids: [UInt32] { Array(owners.keys) }
    subscript(_ id: UInt32) -> pid_t? { owners[id]?.pid }

    func target(_ id: UInt32) -> WindowTarget? {
        self[id].flatMap { WindowTarget(observed: (id, $0)) }
    }

    // A partial startup scan can miss a still-live, even parked, window.
    // Keep observing it until a real AX reading reaches this brain.
    mutating func beginSession() {
        for id in owners.keys { owners[id]?.reported = false }
    }

    func needsReport(_ snap: WindowSnapshot) -> Bool {
        guard let owner = owners[snap.windowId] else { return true }
        return !owner.reported && owner.pid == snap.pid
    }

    mutating func setOwner(_ owner: pid_t?, for id: UInt32) -> [Tracking] {
        let previous = self[id]
        guard previous != owner else {
            owners[id]?.reported = true
            return []
        }
        owners[id] = owner.map { Owner(pid: $0) }
        var actions: [Tracking] = []
        if let old = previous {
            counts[old, default: 0] -= 1
            if counts[old] == 0 {
                counts[old] = nil
                actions.append(.stop(old))
            }
        }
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
        guard let owner = owners[id] else { return nil }
        switch observation {
        case .unavailable:
            guard check == .sweep else { return nil }
        case .gone:
            return .gone
        case .present(let record):
            guard record.windowId == id else { return nil }
            guard record.pid == owner.pid else { return .replaced }
            if !record.isDocument {
                guard check == .sweep else { return nil }
                if !isParked(owner.pid) {
                    let misses = owner.hiddenSweeps + 1
                    owners[id]?.hiddenSweeps = misses
                    return misses == 5 ? .hidden : nil
                }
            }
        }
        if owner.hiddenSweeps > 0 { owners[id]?.hiddenSweeps = 0 }
        return nil
    }
}
