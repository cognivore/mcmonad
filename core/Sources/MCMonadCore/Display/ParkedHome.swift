import MCWindowModel
import CoreGraphics

/// Which screen a parked window belongs to: the one it shows a corner on
/// (a non-empty exposure that is a sliver in both dimensions). A park can
/// also leave a one-point row on a neighbour, which is larger in area, so
/// look for a corner before falling back to ordinary placement. If the
/// parking display disconnected, recover on the nearest surviving one.
func homeScreen(for frame: CGRect, among screens: [ScreenInfo]) -> ScreenInfo? {
    if let corner = screens.first(where: {
        let shown = $0.frame.intersection(frame)
        return !shown.isEmpty && shown.width <= parkSliver && shown.height <= parkSliver
    }) { return corner }
    return destinationScreen(for: frame, among: screens)
}

/// A frame of `size` centered on `screen`.
func centeredFrame(of size: CGSize, on screen: CGRect) -> CGRect {
    CGRect(x: screen.midX - size.width / 2,
           y: screen.midY - size.height / 2,
           width: size.width, height: size.height)
}
