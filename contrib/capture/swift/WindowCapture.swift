import MCWindowModel
import ScreenCaptureKit

/// One enumeration per pass, including windows parked offscreen.
package struct WindowCapture {
    private let windows: [CGWindowID: SCWindow]
    private let displays: [CaptureGeometry.Display]

    package init(displays: [CaptureGeometry.Display]) async throws {
        self.displays = displays
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        windows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The caller can still save a note or index the next window if this
    /// one has gone. A reused ID cannot authorise capture of the new owner.
    package func image(of target: WindowTarget) async throws -> CGImage? {
        guard let window = windows[target.windowId],
              let size = Self.size(for: target, owner: window.owningApplication?.processID,
                                   frame: window.frame, displays: displays) else { return nil }
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config
        )
    }

    static func size(for target: WindowTarget, owner: pid_t?, frame: CGRect,
                     displays: [CaptureGeometry.Display]) -> (width: Int, height: Int)? {
        guard target.pid == owner, frame.size.width >= 8, frame.size.height >= 8,
              frame.origin.x.isFinite, frame.origin.y.isFinite, frame.maxX.isFinite, frame.maxY.isFinite
        else { return nil }
        let scale = CaptureGeometry.scale(for: frame, displays: displays)
        guard let width = Int(exactly: (frame.width * scale).rounded(.towardZero)),
              let height = Int(exactly: (frame.height * scale).rounded(.towardZero)),
              width > 0, height > 0, !width.multipliedReportingOverflow(by: height).overflow else { return nil }
        return (width, height)
    }
}
