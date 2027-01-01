@testable import MCCapture
import CoreGraphics
import MCWindowModel
import Testing

enum WindowCaptureChecks {
    @Test static func captureRequiresTheSelectedOwnerAndRepresentablePixels() throws {
        let target = try #require(WindowTarget(observed: (7, 42)))
        let frame = CGRect(x: 0, y: 0, width: 30.75, height: 15.5)
        let displays = [CaptureGeometry.Display(bounds: frame, scale: 2)]
        let size = try #require(WindowCapture.size(for: target, owner: 42, frame: frame, displays: displays))
        #expect(size.width == 61 && size.height == 31)
        let parked = frame.offsetBy(dx: 400, dy: -100)
        let one = try #require(WindowCapture.size(for: target, owner: 42, frame: parked, displays: displays))
        #expect(one.width == 30 && one.height == 15)
        for owner: Int32? in [nil, 41, -1] {
            #expect(WindowCapture.size(for: target, owner: owner, frame: frame, displays: displays) == nil)
        }
        let unknown = CGRect(x: CGFloat.nan, y: 1, width: 100, height: 100)
        #expect(WindowCapture.size(for: target, owner: 42, frame: unknown, displays: []) == nil)
        for extent: CGFloat in [-10, 0, 7.99, .infinity, .nan, .greatestFiniteMagnitude, 1e15] {
            let square = CGRect(x: 0, y: 0, width: extent, height: extent)
            #expect(WindowCapture.size(for: target, owner: 42, frame: square, displays: []) == nil)
        }
    }
}
