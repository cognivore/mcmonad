@testable import MCQuery
@testable import MCWindowModel
import Foundation
import Testing

enum QueryChecks {
    // MARK: Query socket lookup

    @Test static func checkWorkspaceWindowLookup() {
        func w(_ id: UInt32) -> OverlayWindowEntry {
            OverlayWindowEntry(windowId: id, pid: 1, appName: nil, title: nil, bundleId: nil,
                               workspaceTag: nil, frame: .zero, isFocused: false, isFloating: false)
        }
        let left = CGRect(x: 0, y: 0, width: 100, height: 100)
        let right = CGRect(x: 100, y: 0, width: 100, height: 100)
        let snap = OverlaySnapshot(debugOverlays: false, screens: [
            OverlayScreenEntry(screenId: 0, frame: left, workspaceTag: "1", isActive: true, windows: [w(1), w(2)]),
            OverlayScreenEntry(screenId: 1, frame: right, workspaceTag: "2", isActive: false, windows: [w(3)]),
        ], hiddenWorkspaces: [], ignoredWindows: [])
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: left, in: snap, ignoredWindowIds: { _ in [] }) == [1, 2])
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: right, in: snap, ignoredWindowIds: { _ in [] }) == [3])
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: left, in: snap, ignoredWindowIds: { _ in [50] }) == [1, 2, 50], "ignored ids follow the screen windows")
        // a frame a few pixels off still resolves to the nearest screen
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: CGRect(x: 102, y: 1, width: 100, height: 100), in: snap, ignoredWindowIds: { _ in [] }) == [3])
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: left, in: nil, ignoredWindowIds: { _ in [] }) == [])
        let empty = OverlaySnapshot(debugOverlays: false, screens: [], hiddenWorkspaces: [], ignoredWindows: [])
        precondition(WorkspaceWindowLookup.windowIds(forScreenFrame: left, in: empty, ignoredWindowIds: { _ in [] }) == [])
    }
}
