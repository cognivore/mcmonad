import MCWindowModel
import CoreGraphics
import Foundation

/// The largest extent, in points, that a parked window may show of itself
/// on a display in at least one dimension.
let parkSliver: CGFloat = 2

/// Is this frame parked: on every display, what shows of it is at most a
/// sliver in one dimension (or nothing at all)?
///
/// A tiled or floating window always has a real two-dimensional exposure
/// on its own display, so this tells a parked window from one tiled flush
/// against a screen edge. It is deliberately a statement about every
/// display and not about one corner: a park on a screen with neighbours
/// on both sides leaves a one-point row on the neighbour too, and that is
/// still a park. The brain applies the same rule
/// (`MCMonad.Kernel.Geometry.frameIsParked`). The two must agree because the
/// brain decides when to re-send a park and the core decides whether a
/// re-sent park still needs a write.
func isAlreadyParked(_ frame: CGRect, screens: [ScreenInfo]) -> Bool {
    screens.allSatisfy { screen in
        let shown = screen.frame.intersection(frame)
        return shown.isNull || shown.width <= parkSliver || shown.height <= parkSliver
    }
}

/// Where to put a window of `windowSize` so that it is parked, for a
/// window living on `screen`. The window keeps its size: shrinking it
/// would make every terminal and browser reflow on each workspace switch.
///
/// Only the two bottom corners are candidates. A window is hidden by
/// hanging it off a left or right edge; macOS pulls a window whose title
/// bar is above the top of a display back down, and may pull one that is
/// below the bottom back up, so the horizontal overhang is the part that
/// has to hold.
///
/// Preference, first match wins:
///   0. a bottom corner of the window's own screen with no display at all
///      beside it in the direction the window hangs, so that nothing macOS
///      does to the vertical position can bring it into view;
///   1. a bottom corner of the window's own screen that shows nothing on
///      any other display;
///   2. a bottom corner of its own screen that is still a park (a sliver
///      on a neighbour), which is all a screen with a neighbour on each
///      side can offer;
///   3. a bottom corner of another display that shows nothing elsewhere,
///      nearest first, for a screen boxed in so tightly that its own
///      corners would put the window in full view on a neighbour;
///   4. the rightmost edge if overlapping displays share all the other corners.
/// Computed fresh on every call: displays come and go.
func parkOrigin(for screen: CGRect, among allScreens: [ScreenInfo], windowSize: CGSize) -> CGPoint {
    func parked(_ target: CGRect) -> Bool { isAlreadyParked(target, screens: allScreens) }
    func clean(_ home: CGRect, _ target: CGRect) -> Bool {
        parked(target) && !allScreens.contains { $0.frame != home && $0.frame.intersects(target) }
    }
    let own = bottomCornerFrames(of: screen, size: windowSize)
    if let free = own.first(where: { hangsFree($0, off: screen, among: allScreens) && clean(screen, $0) }) {
        return free.origin
    }
    if let solo = own.first(where: { clean(screen, $0) }) { return solo.origin }
    if let ok = own.first(where: parked) { return ok.origin }
    let frames = allScreens.map(\.frame)
    let others = frames.filter { $0 != screen }.sorted { $0.centerDistance(to: screen) < $1.centerDistance(to: screen) }
    for other in others {
        if let away = bottomCornerFrames(of: other, size: windowSize).first(where: { clean(other, $0) }) {
            return away.origin
        }
    }
    // At most one point remains on any display, even after a vertical clamp.
    let rightmost = frames.reduce(screen) { $1.maxX > $0.maxX ? $1 : $0 }
    return bottomRight(of: rightmost)
}

/// Where to put a window that did not stay at its `parkOrigin`: the nearest
/// bottom corner of any display with nothing beside it, so that being pulled
/// up brings only a sliver into view. A screen with a display on each side
/// has no such corner of its own. Nil when no display has one.
func fallbackParkOrigin(for screen: CGRect, among allScreens: [ScreenInfo], windowSize: CGSize) -> CGPoint? {
    let frames = allScreens.map(\.frame)
    for home in frames.sorted(by: { $0.centerDistance(to: screen) < $1.centerDistance(to: screen) }) {
        if let hit = bottomCornerFrames(of: home, size: windowSize).first(where: { target in
            hangsFree(target, off: home, among: allScreens) && isAlreadyParked(target, screens: allScreens)
        }) { return hit.origin }
    }
    return nil
}

private func bottomRight(of s: CGRect) -> CGPoint {
    CGPoint(x: s.maxX - 1, y: s.maxY - 1)
}

private func bottomCornerFrames(of s: CGRect, size: CGSize) -> [CGRect] {
    [bottomRight(of: s), CGPoint(x: s.minX - (size.width - 1), y: s.maxY - 1)]
        .map { CGRect(origin: $0, size: size) }
}

/// No display lies in the columns a window hanging off `home` covers, apart
/// from those above or below `home` itself.
private func hangsFree(_ target: CGRect, off home: CGRect, among screens: [ScreenInfo]) -> Bool {
    !screens.contains { display in
        let screen = display.frame
        return screen != home && screen.maxX > target.minX && screen.minX < target.maxX
            && !(screen.minX >= home.minX && screen.maxX <= home.maxX)
    }
}
