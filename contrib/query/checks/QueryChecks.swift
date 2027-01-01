@testable import MCQuery
@testable import MCWindowModel
import Foundation
import Testing

enum QueryChecks {
    @Test static func answersFollowTheOldestMatchingWaiter() {
        let calls = PendingReplies<Int, [UInt32]>()
        let immediate = DispatchTimeInterval.milliseconds(0)
        let first = calls.query(1, timeout: immediate) {
            let other = calls.query(2, timeout: immediate) {
                let last = calls.query(1, timeout: immediate) {
                    #expect(calls.deliver([11], matching: { $0 == 1 }) == 1)
                    #expect(calls.deliver([], matching: { $0 == 1 }) == 1)
                    #expect(calls.deliver([99], matching: { $0 == 1 }) == nil)
                    #expect(calls.deliver([22], matching: { $0 == 2 }) == 2)
                }
                guard case .received([]) = last else {
                    Issue.record("The second waiter must receive a valid empty reply.")
                    return
                }
            }
            guard case .received([22]) = other else {
                Issue.record("An overlapping request for another screen lost its reply.")
                return
            }
        }
        guard case .received([11]) = first else {
            Issue.record("The oldest request did not keep its original answer.")
            return
        }
        let expired = calls.query(1, timeout: immediate) {}
        guard case .timedOut = expired else {
            Issue.record("An expired waiter inherited a previous answer.")
            return
        }
        #expect(calls.deliver([99], matching: { _ in true }) == nil)
    }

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
