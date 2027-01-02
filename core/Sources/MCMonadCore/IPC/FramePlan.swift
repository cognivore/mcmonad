import CoreGraphics
import MCWindowModel

/// A resolved, non-fullscreen window. AX clamps a resize to the display the
/// window occupies when the write lands. Staging takes priority over growth.
struct FramePlan {
    enum Write: Equatable {
        case position(CGPoint)
        case size
    }

    enum Resize {
        case positionFirst, sizeFirst

        init(_ target: CGRect, from current: CGRect?) {
            guard let current else { self = .sizeFirst; return }
            let grows = target.width > current.width + 0.5 || target.height > current.height + 0.5
            self = grows ? .positionFirst : .sizeFirst
        }

        func writes(to target: CGRect) -> (first: Write, second: Write) {
            let move = Write.position(target.origin)
            return self == .positionFirst ? (move, .size) : (.size, move)
        }
    }

    let assignment: FrameAssignment
    private let stage: CGPoint?
    private let resize: Resize
    private var steps: (first: Write, second: Write) { resize.writes(to: assignment.frame) }

    init(_ assignment: FrameAssignment, current: CGRect?, screens: [ScreenInfo]) {
        self.assignment = assignment
        let target = assignment.frame
        if let current, let screen = destinationScreen(for: target, among: screens),
           let origin = stagingOrigin(target: target, current: current.size, screen: screen.frame,
                                      others: screens.compactMap { $0.frame == screen.frame ? nil : $0.frame }) {
            stage = origin
            resize = .sizeFirst
        } else {
            stage = nil
            resize = Resize(target, from: current)
        }
    }

    /// Complete each phase across the whole batch before starting the next.
    /// Repeat the size on the destination display to undo any earlier clamp.
    static func forEachWrite<Window>(
        in batch: [(FramePlan, Window)],
        _ perform: (FrameAssignment, Window, Int, Write) -> Void
    ) {
        func phase(_ index: Int, _ select: (FramePlan) -> Write?) {
            for (plan, window) in batch {
                if let write = select(plan) { perform(plan.assignment, window, index, write) }
            }
        }
        phase(0) { $0.stage.map(Write.position) }
        phase(1) { $0.steps.first }
        phase(2) { $0.steps.second }
        phase(3) { _ in .size }
    }
}

/// Even if an application had no AX element at placement time, the
/// assignment still identifies the requested rectangle and its owner.
extension FrameAssignment {
    /// Report both late success and refusal. The brain closes an open
    /// repair on success and owns the retry budget for a refusal.
    func reverify(_ observed: WindowSnapshot) -> IPCEvent? {
        guard target.matches(observed), observed.frame.hasOrderedFiniteEdges else { return nil }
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
    if let best = screens.max(by: { $0.frame.overlapArea(with: frame) < $1.frame.overlapArea(with: frame) }),
       best.frame.overlapArea(with: frame) > 0 {
        return best
    }
    return screens.min { $0.frame.centerDistance(to: frame) < $1.frame.centerDistance(to: frame) }
}
