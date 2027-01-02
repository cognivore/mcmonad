import MCWindowModel
@testable import MCWindowServer
import Foundation
import Testing

enum FramePlanChecks {
    private static let row = (0..<3).map { i in
        ScreenInfo(screenId: i, frame: CGRect(x: i * 1000, y: 0, width: 1000, height: 800),
                   uuid: "u\(i)", name: "s\(i)", role: .primary)
    }

    private static func snapshot(_ frame: CGRect, id: UInt32 = 7, pid: Int32 = 11) -> WindowSnapshot {
        WindowSnapshot(windowId: id, pid: pid, frame: frame,
                       level: 0, tags: 1, attributes: 2, parentId: 0)
    }

    private static func assignment(_ frame: CGRect, id: UInt32 = 7, pid: Int32 = 11) throws -> FrameAssignment {
        let line = """
            {"windowId":\(id),"pid":\(pid),"frame":{
              "x":\(frame.origin.x),"y":\(frame.origin.y),"w":\(frame.width),"h":\(frame.height)}}
            """
        return try JSONDecoder().decode(FrameAssignment.self, from: Data(line.utf8))
    }

    @Test static func aQueuedVisibilityChangeCannotAffectTheNextOwner() throws {
        let target = try JSONDecoder().decode(WindowTarget.self, from: Data(#"{"windowId":7,"pid":11}"#.utf8))
        #expect(target.resolve { _ in snapshot(.zero) } == snapshot(.zero))
        #expect(target.resolve { _ in nil } == nil)
        #expect(target.resolve { _ in snapshot(.zero, pid: 12) } == nil)
        #expect(target.resolve { _ in snapshot(.zero, id: 8) } == nil)
    }

    @Test static func activationChecksOwnershipAtEachAttempt() throws {
        let target = try #require(WindowTarget(observed: (7, 11)))
        var seen = SkyLightQuery.Observation.present(snapshot(.zero))
        var fallback: [(UInt32, Int32)] = []
        func check(ax: Bool = true) -> Bool {
            target.isCurrent(observe: { id in
                #expect(id == 7)
                return seen
            }, viaAX: { id, pid in
                fallback.append((id, pid))
                return ax
            })
        }
        #expect(check())
        seen = .present(snapshot(.zero, pid: 12))
        #expect(!check())
        seen = .gone
        #expect(!check())
        seen = .present(snapshot(.zero, id: 8))
        #expect(!check())
        #expect(fallback.isEmpty)
        seen = .unavailable(.iterator)
        #expect(check())
        #expect(!check(ax: false))
        #expect(fallback.count == 2 && fallback.allSatisfy { $0 == (7, 11) })
    }

    @Test static func oneDisplaySnapshotForTheWholeBatch() {
        let pair = Array(row.prefix(2))
        func screen(_ x: CGFloat, _ y: CGFloat) -> Int? {
            destinationScreen(for: CGRect(x: x, y: y, width: 100, height: 100), among: pair)?.screenId
        }
        #expect(destinationScreen(for: .zero, among: []) == nil)
        #expect(screen(950, 100) == 0)  // equal areas, first display wins
        #expect(screen(950.25, 100) == 1)
        #expect(screen(950, 900) == 0)  // no overlap, equally distant
        #expect(screen(951, 900) == 1)
    }

    @Test static func sharedGeometryHandlesBoundaryAndInvalidRectangles() {
        let neg = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)
        #expect(neg.overlapArea(with: CGRect(x: -100, y: -50, width: 200, height: 100)) == 5000)
        #expect(neg.overlapArea(with: CGRect(x: 0, y: 0, width: 100, height: 100)) == 0)
        #expect(neg.overlapArea(with: CGRect(x: -100, y: -50, width: 0, height: 100)) == 0)
        #expect(neg.overlapArea(with: .null) == 0)
        #expect(CGRect.infinite.overlapArea(with: CGRect(x: -10, y: -20, width: 30, height: 40)) == 1200)
        #expect(CGRect.infinite.overlapArea(with: CGRect(x: 0, y: 0, width: 0, height: 40)) == 0)
        #expect(CGRect(x: 100, y: 100, width: -50, height: -50)
            .overlapArea(with: CGRect(x: 50, y: 50, width: 50, height: 50)) == 2500)

        #expect(CGRect(x: -200, y: -100, width: 100, height: 40).center == CGPoint(x: -150, y: -80))
        #expect(CGRect(x: -3, y: -4, width: 0, height: 0).centerDistance(to: CGPoint.zero) == 5)
        let near = CGRect(x: 1e200, y: 0, width: 10, height: 10)
        let far = CGRect(x: 2e200, y: 0, width: 10, height: 10)
        #expect(near.centerDistance(to: CGRect.zero).isFinite)
        #expect(near.centerDistance(to: CGRect.zero) < far.centerDistance(to: CGRect.zero))

        let want = CGRect(x: -12.0, y: 705.5, width: 1146.0, height: 300.0)
        let got = CGRect(x: -13.5, y: 706.0, width: 1146.0, height: 299.0)
        let delta = FrameAssignment.Delta(from: want, to: got)
        #expect(!delta.matches && delta.compactDescription == "(-1.5,0.5,0,-1)")
        #expect(want.compactDescription == "(-12,705.5,1146,300)")
        #expect(!FrameAssignment.Delta(from: want, to: CGRect(x: CGFloat.nan, y: 705.5, width: 1146, height: 300)).matches)
        #expect(!FrameAssignment.Delta(from: want, to: CGRect(x: CGFloat.infinity, y: 705.5, width: 1146, height: 300)).matches)
    }

    @Test static func overlappingDisplaysStillOfferAParkingCorner() {
        // The lower displays share both bottom corners. Neither corner
        // of the top display is safe, even before any vertical clamp.
        let screens = [
            CGRect(x: 100, y: 0, width: 800, height: 600),
            CGRect(x: 0, y: 600, width: 1000, height: 800),
            CGRect(x: 0, y: 620, width: 1000, height: 780)
        ].enumerated().map { id, frame in
            ScreenInfo(screenId: id, frame: frame, uuid: "u\(id)", name: "s\(id)", role: .primary)
        }
        let window = snapshot(CGRect(x: 150, y: 50, width: 400, height: 300))
        var parking = Parking()
        guard case let .move(target, _, _) = parking.plan(window, screens: screens) else {
            Issue.record("A visible window needs a parking target.")
            return
        }
        #expect(target.size == window.frame.size)
        #expect(parking.plan(snapshot(target), screens: screens) == .alreadyParked)
        #expect(isAlreadyParked(target.offsetBy(dx: 0, dy: -250), screens: screens))
    }

    @Test static func stageBeforeMovingEvenWhenGrowing() throws {
        let tile = CGRect(x: 700.25, y: 10.5, width: 299.75, height: 600)
        let grow = CGRect(x: 1200.5, y: 40, width: 400, height: 300)
        let parked = CGRect(x: 999, y: 799, width: 800.5, height: 200)
        let small = CGRect(x: 20, y: 20, width: 300, height: 300)
        let batch: [(FramePlan, UInt32)] = [
            (FramePlan(try assignment(tile), current: parked, screens: row), 7),
            (FramePlan(try assignment(grow, id: 8), current: small, screens: row), 8),
        ]
        var phases = Array(repeating: [FramePlan.Write](), count: 4)
        var ids: [UInt32] = []
        FramePlan.forEachWrite(in: batch) { assignment, handle, phase, write in
            #expect(assignment.windowId == handle)
            phases[phase].append(write)
            ids.append(handle)
        }
        #expect(ids == [7, 7, 8, 7, 8, 7, 8])
        #expect(phases == [
            [.position(CGPoint(x: 199.5, y: 10.5))],
            [.size, .position(grow.origin)],
            [.position(tile.origin), .size],
            [.size, .size]
        ])
    }

    @Test static func halfPointGrowthAndTwoPointSpillNeedNoSpecialOrder() throws {
        let target = CGRect(x: 700, y: 20, width: 300, height: 500)
        let a = try assignment(target)
        func writes(_ width: CGFloat?, _ height: CGFloat = 500) -> [FramePlan.Write] {
            let current = width.map { CGRect(x: 0, y: 0, width: $0, height: height) }
            var result: [FramePlan.Write] = []
            FramePlan.forEachWrite(in: [(FramePlan(a, current: current, screens: row), 7)]) {
                _, _, _, write in result.append(write)
            }
            return result
        }
        let move = FramePlan.Write.position(target.origin)
        #expect(writes(nil) == [.size, move, .size])
        #expect(writes(299.5, 499.5) == [.size, move, .size])
        #expect(writes(299.25) == [move, .size, .size])
        #expect(writes(300, 499.25) == [move, .size, .size])
        #expect(writes(302) == [.size, move, .size])
        #expect(writes(302.25) == [.position(CGPoint(x: 697.75, y: 20)), .size, move, .size])
    }

    @Test static func delayedReadbackRequiresBothIdentifiers() throws {
        let want = CGRect(x: -225.5, y: 20.75, width: 600.5, height: 480)
        let a = try assignment(want)
        let smaller = CGRect(x: -225.5, y: 21.25, width: 579.5, height: 478.5)
        #expect(a.delta(smaller).compactDescription == "(0,0.5,-21,-1.5)")
        #expect(a.reverify(snapshot(want, pid: 12)) == nil)
        #expect(a.reverify(snapshot(want, id: 8)) == nil)
        for component in [\CGRect.origin.x, \.origin.y, \.size.width, \.size.height] {
            for delta: CGFloat in [-1.5, -1.25, 0, 1.25, 1.5] {
                var actual = want
                actual[keyPath: component] += delta
                #expect(a.delta(actual).matches == (abs(delta) < 1.5))
                guard case let .windowFrameDefied(wid, pid, target, observed) = a.reverify(snapshot(actual))
                else {
                    Issue.record("Both a late success and a refusal must reach the repair owner.")
                    continue
                }
                #expect(wid == 7 && pid == 11 && target == want && observed == actual)
            }
        }
    }

    @Test static func aStaleAssignmentCannotCancelTheNewOwnersWatch() throws {
        let frame = CGRect(x: 5, y: 10, width: 160, height: 120)
        var parking = Parking()
        let watch = parking.watch(snapshot(frame, pid: 12))
        parking.placed(try assignment(frame))
        #expect(parking.isWatching(watch))
        parking.placed(try assignment(frame, pid: 12))
        #expect(!parking.isWatching(watch))
    }

    @Test static func rapidSwitchesRetireOnlyObsoleteFrameChecks() throws {
        let frame = CGRect(x: 0, y: 30, width: 3440, height: 1410)
        let target = try assignment(frame)
        var parking = Parking()
        let first = parking.watch(target)
        parking.shown(7, pid: 11)
        parking.hiding(7, pid: 12)
        #expect(parking.isWatching(first))
        parking.hiding(7, pid: 11) // even if the window is already off screen
        #expect(!parking.isWatching(first))
        let hidden = parking.watch(snapshot(frame))
        parking.hiding(7, pid: 11)
        #expect(parking.isWatching(hidden))
        parking.placed(target)
        let second = parking.watch(target)
        parking.finish(first)
        #expect(!parking.isWatching(first) && !parking.isWatching(hidden))
        #expect(parking.isWatching(second))
        parking.placed(target)
        #expect(!parking.isWatching(second))
        let last = parking.watch(target)
        parking.retired(7, pid: 11)
        #expect(!parking.isWatching(last))
    }

    @Test static func aRepeatedHideCanSeeAnEscapeBeforeTheTimerFires() {
        let visible = snapshot(CGRect(x: 1100, y: 100, width: 400, height: 300))
        var parking = Parking()
        let initial = parking.plan(visible, screens: row)
        guard case let .move(corner, _, false) = initial else {
            Issue.record("A first hide needs the ordinary parking corner.")
            return
        }
        let old = parking.watch(visible)
        #expect(parking.plan(snapshot(corner), screens: row) == .alreadyParked)
        parking.finish(old)
        #expect(parking.plan(visible, screens: row) == initial)
        let current = parking.watch(visible)
        parking.hiding(visible.windowId, pid: visible.pid)
        let escaped = parking.plan(visible, screens: row)
        guard case let .move(fallback, _, true) = escaped else {
            Issue.record("The same window came back during its watch. A repeated hide must use the free edge.")
            return
        }
        #expect(fallback != corner)
        #expect(isAlreadyParked(fallback.offsetBy(dx: 0, dy: -500), screens: row))
        parking.finish(current)
        #expect(parking.plan(visible, screens: row) == escaped)
    }

    @Test static func onlyTheCurrentHideCanMoveAWindowAgain() {
        let frame = CGRect(x: 1100, y: 100, width: 400.25, height: 300.5)
        let first = snapshot(frame)
        let replacement = snapshot(frame, pid: 12)
        var parking = Parking()
        func returned(_ watch: Parking.Watch, _ seen: WindowSnapshot) -> Bool {
            parking.returned(watch, observed: seen, screens: row)
        }
        let old = parking.watch(first)
        #expect(!returned(old, replacement))
        #expect(!returned(old, snapshot(frame, id: 8)))
        parking.shown(first.windowId, pid: replacement.pid)
        #expect(parking.isWatching(old))
        parking.shown(first.windowId, pid: first.pid)
        #expect(!returned(old, first))
        let current = parking.watch(first)
        #expect(!returned(old, first))
        parking.finish(old)
        #expect(parking.isWatching(current))

        let corner = CGRect(origin: CGPoint(x: 1999, y: 799), size: frame.size)
        let ordinary = Parking.Plan.move(target: corner, screen: row[1].frame, stray: false)
        #expect(parking.plan(first, screens: []) == .noScreen)
        #expect(parking.plan(snapshot(corner), screens: row) == .alreadyParked)
        #expect(!returned(current, snapshot(corner)))
        #expect(returned(current, first))
        let retried = parking.plan(first, screens: row)
        parking.finish(current)
        #expect(parking.plan(first, screens: row) == retried)
        #expect(!parking.isWatching(current))
        #expect(parking.plan(replacement, screens: row) == ordinary)
        guard case .move(let safe, _, true) = parking.plan(first, screens: row) else {
            Issue.record("The window that came back needs a free edge on later hides.")
            return
        }
        #expect(safe.size == frame.size && safe.origin.y == 799)
        parking.retired(first.windowId, pid: first.pid)
        #expect(parking.plan(first, screens: row) == ordinary)
        #expect(safe.origin.x == -399.25 || safe.origin.x == 2999)
        #expect(isAlreadyParked(safe.offsetBy(dx: 0, dy: -500), screens: row))
    }
}
