import CoreGraphics
import MCWindowModel

/// A resolved, non-fullscreen window. AX clamps a resize to the display the
/// window occupies when the write lands. Staging takes priority over growth.
struct FramePlan {
    enum Write: Equatable {
        case position(CGPoint)
        case size
    }

    private enum Order {
        case stage(CGPoint), positionFirst, sizeFirst
    }

    static func grows(_ target: CGRect, from current: CGRect?) -> Bool {
        guard let current else { return false }
        return target.width > current.width + 0.5 || target.height > current.height + 0.5
    }

    let assignment: FrameAssignment
    private let order: Order

    init(_ assignment: FrameAssignment, current: CGRect?, screens: [ScreenInfo]) {
        self.assignment = assignment
        let target = assignment.frame
        if let current, let screen = destinationScreen(for: target, among: screens),
           let origin = stagingOrigin(target: target, current: current.size,
                                      screen: screen.frame,
                                      others: screens.map(\.frame).filter { $0 != screen.frame }) {
            order = .stage(origin)
        } else {
            order = Self.grows(target, from: current) ? .positionFirst : .sizeFirst
        }
    }

    /// Complete each phase across the whole batch before starting the next.
    /// Repeat the size on the destination display to undo any earlier clamp.
    static func forEachWrite<Window>(
        in batch: [(FramePlan, Window)],
        _ perform: (FrameAssignment, Window, Int, Write) -> Void
    ) {
        for (plan, window) in batch {
            if case .stage(let point) = plan.order {
                perform(plan.assignment, window, 0, .position(point))
            }
        }
        for phase in 1...2 {
            for (plan, window) in batch {
                let position: Bool
                switch plan.order {
                case .positionFirst: position = phase == 1
                case .stage, .sizeFirst: position = phase == 2
                }
                let target = plan.assignment
                perform(target, window, phase, position ? .position(target.frame.origin) : .size)
            }
        }
        for (plan, window) in batch {
            perform(plan.assignment, window, 3, .size)
        }
    }
}

/// Even if an application had no AX element at placement time, the
/// assignment still identifies the requested rectangle and its owner.
extension FrameAssignment {
    struct Delta {
        // Signed offsets. CGRect would normalise a negative width or height.
        let x, y, w, h: CGFloat

        /// Match the brain's per-component tolerance in repairStep.
        var matches: Bool { abs(x) < 1.5 && abs(y) < 1.5 && abs(w) < 1.5 && abs(h) < 1.5 }
    }

    func delta(_ actual: CGRect) -> Delta {
        Delta(x: actual.origin.x - frame.origin.x, y: actual.origin.y - frame.origin.y,
              w: actual.width - frame.width, h: actual.height - frame.height)
    }

    /// Report both late success and refusal. The brain closes an open
    /// repair on success and owns the retry budget for a refusal.
    func reverify(_ observed: WindowSnapshot) -> IPCEvent? {
        guard observed.windowId == windowId, observed.pid == pid else { return nil }
        return .windowFrameDefied(windowId: observed.windowId, pid: observed.pid,
                                  want: frame, frame: observed.frame)
    }
}

/// The display for a frame, using one screen snapshot for the whole batch.
/// Prefers the screen with the largest overlap; if the window overlaps no
/// screen (e.g. it was already parked far off-screen by an earlier hide),
/// picks the one whose centre is nearest. All frames are in screen coords
/// (origin top-left), matching `currentScreens()`.
func destinationScreen(for frame: CGRect, among screens: [ScreenInfo]) -> ScreenInfo? {
    guard !screens.isEmpty else { return nil }
    if let best = screens.max(by: { overlapArea($0.frame, frame) < overlapArea($1.frame, frame) }),
       overlapArea(best.frame, frame) > 0 {
        return best
    }
    return screens.min(by: {
        centreDistanceSquared($0.frame, frame) < centreDistanceSquared($1.frame, frame)
    })
}

private func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    return i.isNull ? 0 : i.width * i.height
}

private func centreDistanceSquared(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let dx = a.midX - b.midX
    let dy = a.midY - b.midY
    return dx * dx + dy * dy
}
