import MCWindowModel
import CoreGraphics

/// Which screen a parked window belongs to: the one it shows a corner on
/// (a non-empty exposure that is a sliver in both dimensions). A park can
/// also leave a one-point row on a neighbour, which is larger in area, so
/// the corner is looked for first and the largest overlap is only the
/// answer for a frame that is not parked.
func homeScreen(for frame: CGRect, among screens: [ScreenInfo]) -> ScreenInfo? {
    if let corner = screens.first(where: {
        let shown = $0.frame.intersection(frame)
        return !shown.isEmpty && shown.width <= parkSliver && shown.height <= parkSliver
    }) { return corner }
    return screens.max { $0.frame.overlapArea(with: frame) < $1.frame.overlapArea(with: frame) }
}

/// A frame of `size` centered on `screen`.
func centeredFrame(of size: CGSize, on screen: CGRect) -> CGRect {
    CGRect(x: screen.midX - size.width / 2,
           y: screen.midY - size.height / 2,
           width: size.width, height: size.height)
}
