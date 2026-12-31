import CoreGraphics
import MCWindowModel

extension WindowTarget {
    func resolve(using query: (UInt32) -> WindowSnapshot?) -> WindowSnapshot? {
        guard let value = query(windowId), value.windowId == windowId, value.pid == pid else { return nil }
        return value
    }
}

struct Parking {
    /// A check belongs to one command. Returning to the same window and
    /// target after a workspace switch must not revive an older timer.
    final class Watch {
        let windowId: UInt32
        let pid: Int32

        fileprivate enum Intent { case park, place }
        fileprivate let intent: Intent

        fileprivate init(_ windowId: UInt32, _ pid: Int32, _ intent: Intent) {
            self.windowId = windowId
            self.pid = pid
            self.intent = intent
        }
    }

    enum Plan: Equatable {
        case noScreen, alreadyParked
        case move(target: CGRect, screen: CGRect, stray: Bool)
    }

    private var active: [UInt32: Watch] = [:]
    private var strays: [UInt32: Int32] = [:]

    private mutating func start(_ watch: Watch) -> Watch {
        active[watch.windowId] = watch
        return watch
    }

    mutating func watch(_ moved: WindowSnapshot) -> Watch {
        start(Watch(moved.windowId, moved.pid, .park))
    }

    mutating func watch(_ frame: FrameAssignment) -> Watch {
        start(Watch(frame.windowId, frame.pid, .place))
    }

    private mutating func cancel(_ windowId: UInt32, _ pid: Int32) {
        if active[windowId]?.pid == pid { active[windowId] = nil }
    }

    mutating func placed(_ frame: FrameAssignment) {
        cancel(frame.windowId, frame.pid)
    }

    // The raise immediately after set-frames preserves its readback.
    // Reasserting a hide also preserves the existing parking timer.
    mutating func shown(_ windowId: UInt32, pid: pid_t) {
        if active[windowId]?.intent == .park { cancel(windowId, pid) }
    }

    mutating func hiding(_ windowId: UInt32, pid: pid_t) {
        if active[windowId]?.intent == .place { cancel(windowId, pid) }
    }

    mutating func retired(_ windowId: UInt32, pid: pid_t) {
        cancel(windowId, pid)
        if strays[windowId] == pid { strays[windowId] = nil }
    }

    func isWatching(_ watch: Watch) -> Bool {
        active[watch.windowId] === watch
    }

    mutating func finish(_ watch: Watch) {
        if isWatching(watch) { active[watch.windowId] = nil }
    }

    /// A window pulled back by macOS needs a free edge on every later
    /// hide. A different owner of the same window number starts fresh.
    mutating func returned(_ watch: Watch, observed: WindowSnapshot, screens: [ScreenInfo]) -> Bool {
        guard watch.intent == .park, isWatching(watch),
              observed.windowId == watch.windowId, observed.pid == watch.pid,
              !isAlreadyParked(observed.frame, screens: screens)
        else { return false }
        strays[watch.windowId] = watch.pid
        return true
    }

    func plan(_ window: WindowSnapshot, screens: [ScreenInfo]) -> Plan {
        guard !screens.isEmpty else { return .noScreen }
        guard !isAlreadyParked(window.frame, screens: screens) else { return .alreadyParked }
        guard let screen = destinationScreen(for: window.frame, among: screens) else { return .noScreen }
        let stray = strays[window.windowId] == window.pid
        let size = window.frame.size
        let fallback = stray ? fallbackParkOrigin(for: screen.frame, among: screens, windowSize: size) : nil
        let origin = fallback ?? parkOrigin(for: screen.frame, among: screens, windowSize: size)
        return .move(target: CGRect(origin: origin, size: size), screen: screen.frame, stray: stray)
    }
}
