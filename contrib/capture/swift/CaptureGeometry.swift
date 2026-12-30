import AppKit

/// The display scale is shared by the background index and explicit saves.
package enum CaptureGeometry {
    /// A display as the capture needs it: where it is in global display
    /// coordinates (top-left origin, as window frames are) and its backing
    /// scale.
    package struct Display: Equatable, Sendable {
        let bounds: CGRect
        let scale: CGFloat
    }

    /// The backing scale a window is drawn at: that of the display holding
    /// most of it. ScreenCaptureKit pads a capture asked for at a larger
    /// scale rather than enlarging it, which leaves a 1× window's text a
    /// sliver in one corner that OCR cannot read. A window on no display
    /// (none known) is taken at 1×.
    package static func scale(for frame: CGRect, displays: [Display]) -> CGFloat {
        let best = displays
            .map { d -> (CGFloat, CGFloat) in
                let i = d.bounds.intersection(frame)
                return (i.isNull ? 0 : i.width * i.height, d.scale)
            }
            .max { $0.0 < $1.0 }
        guard let best, best.0 > 0 else { return 1 }
        return best.1
    }

    @MainActor package static func attachedDisplays() -> [Display] {
        NSScreen.screens.compactMap { screen -> Display? in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return Display(bounds: CGDisplayBounds(n.uint32Value), scale: screen.backingScaleFactor)
        }
    }
}
