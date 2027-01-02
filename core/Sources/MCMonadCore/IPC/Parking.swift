import CoreGraphics
import MCWindowModel

struct Parking {
    enum Intent { case park, place }

    /// The reference identifies one command. Returning to the same window
    /// after a workspace switch must never revive an older timer.
    final class Watch {
        let target: WindowTarget
        let intent: Intent

        fileprivate init(_ target: WindowTarget, _ intent: Intent) {
            self.target = target
            self.intent = intent
        }
    }

    enum Plan: Equatable {
        case noScreen, alreadyParked
        case move(target: CGRect, screen: CGRect, stray: Bool)
    }

    private var active: [WindowTarget: Watch] = [:]
    private var strays = Set<WindowTarget>()

    mutating func watch(_ target: WindowTarget, _ intent: Intent) -> Watch {
        let watch = Watch(target, intent)
        active[target] = watch
        return watch
    }

    mutating func placed(_ target: WindowTarget) {
        active[target] = nil
    }

    // Raising after a placement keeps its readback. Hiding again keeps
    // the previous park check until we can tell whether the window escaped.
    mutating func shown(_ target: WindowTarget) {
        if active[target]?.intent == .park { active[target] = nil }
    }

    mutating func hiding(_ target: WindowTarget) {
        if active[target]?.intent == .place { active[target] = nil }
    }

    mutating func retired(_ target: WindowTarget) {
        active[target] = nil
        strays.remove(target)
    }

    func current(_ watch: Watch) -> WindowTarget? {
        active[watch.target] === watch ? watch.target : nil
    }

    mutating func finish(_ watch: Watch) {
        if let target = current(watch) { active[target] = nil }
    }

    mutating func plan(_ target: WindowTarget, from frame: CGRect, screens: [ScreenInfo]) -> Plan {
        guard !screens.isEmpty else { return .noScreen }
        guard !isAlreadyParked(frame, screens: screens) else { return .alreadyParked }
        guard let screen = destinationScreen(for: frame, among: screens) else { return .noScreen }
        // Either a timer or another hide can discover the first escape.
        if active[target]?.intent == .park { strays.insert(target) }
        let stray = strays.contains(target)
        let fallback = stray ? fallbackParkOrigin(for: screen.frame, among: screens, windowSize: frame.size) : nil
        let origin = fallback ?? parkOrigin(for: screen.frame, among: screens, windowSize: frame.size)
        return .move(target: CGRect(origin: origin, size: frame.size), screen: screen.frame, stray: stray)
    }
}
