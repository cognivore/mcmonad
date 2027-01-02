import MCWindowModel
import Foundation

/// How many times a window that has just appeared is read, at most, before
/// the brain is told what it said.
let maxWindowReads = 4

/// The pause between two readings of a window that has just appeared.
let windowRereadNanoseconds: UInt64 = 100_000_000

/// Whether to read a window that has just appeared again, after `reads`
/// readings, before telling the brain about it.
///
/// A window is reported once, and what it says of itself then decides for
/// good whether it is tiled or left floating where its application put it.
/// An application still putting a window up can say less than is true. A
/// full Chrome window read while it was sliding into place had no usable
/// fullscreen or zoom button, and was floated at a size it was passing
/// through.
///
/// Only an ordinary window that says it cannot be made full screen or
/// resized is doubted: a dialog is what it says it is. One that really
/// cannot is reported a moment later than it would have been, and it is
/// left where its application put it either way.
func shouldReadAgain(_ info: WindowInfo, reads: Int) -> Bool {
    info.subrole == "AXStandardWindow"
        && (info.isFixedSize || !info.hasFullscreenButton)
        && reads < maxWindowReads
}

/// A SkyLight document can precede its Accessibility entry. A failed
/// lookup gets a fresh chance on the next sweep. Persistent failures
/// back off to the previous thirty-second interval.
struct WindowAdmission {
    enum Rejection: String { case unavailable, noCloseButton, systemUI }
    enum Decision {
        case accept(WindowInfo)
        case reread(Ticket)
        case deferred(Rejection, sweeps: UInt64)
    }

    /// A window number and PID can both recur. The suspended read
    /// must still own this particular attempt when it resumes.
    final class Ticket {
        let id: UInt32
        let pid: pid_t
        fileprivate init(_ snap: WindowSnapshot) { id = snap.windowId; pid = snap.pid }
    }
    private var waiting: [UInt32: Ticket] = [:]

    private struct Miss {
        let pid: pid_t
        let tick, delay: UInt64
    }

    private var misses: [UInt32: Miss] = [:]
    private var tick: UInt64 = 0

    mutating func beginSweep() { tick &+= 1 }
    mutating func forget(_ id: UInt32) {
        misses[id] = nil
        waiting[id] = nil
    }

    func settling(_ snap: WindowSnapshot) -> Bool { waiting[snap.windowId]?.pid == snap.pid }

    mutating func take(_ ticket: Ticket) -> Bool {
        guard waiting[ticket.id] === ticket else { return false }
        waiting[ticket.id] = nil
        return true
    }

    func due(_ snap: WindowSnapshot) -> Bool {
        guard let last = misses[snap.windowId], last.pid == snap.pid else { return true }
        return tick &- last.tick >= last.delay
    }

    mutating func inspect(_ snap: WindowSnapshot, _ info: WindowInfo?, reads: Int,
                          restoring: WindowTarget? = nil) -> Decision {
        waiting[snap.windowId] = nil
        guard let info, info.windowId == snap.windowId, info.pid == snap.pid else {
            return deferWindow(snap, .unavailable)
        }
        // Notification alerts can have both a document level and a close button.
        switch info.bundleId {
        case "com.apple.UserNotificationCenter", "com.apple.notificationcenterui":
            return deferWindow(snap, .systemUI)
        default: break
        }
        // A restart must also recover an admitted window without a close button.
        let known = restoring?.matches(snap) == true
        guard known || info.hasCloseButton else { return deferWindow(snap, .noCloseButton) }
        misses[snap.windowId] = nil
        guard !known, shouldReadAgain(info, reads: reads) else { return .accept(info) }
        let ticket = Ticket(snap)
        waiting[ticket.id] = ticket
        return .reread(ticket)
    }

    private mutating func deferWindow(_ snap: WindowSnapshot, _ reason: Rejection) -> Decision {
        let previous = misses[snap.windowId]
        let last = previous.flatMap { $0.pid == snap.pid ? $0.delay : nil }
        let delay: UInt64 = reason == .systemUI ? 15 : min(15, last.map { 2 * $0 } ?? 1)
        misses[snap.windowId] = Miss(pid: snap.pid, tick: tick, delay: delay)
        if misses.count > 1024, let oldest = misses.min(by: { $0.value.tick < $1.value.tick }) {
            forget(oldest.key)
        }
        return .deferred(reason, sweeps: delay)
    }
}
