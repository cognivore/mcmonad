import ApplicationServices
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
        #expect(target.resolve { _ in .present(snapshot(.zero)) } == snapshot(.zero))
        #expect(target.resolve { _ in .gone } == nil)
        #expect(target.resolve { _ in .unavailable(.iterator) } == nil)
        #expect(target.resolve { _ in .present(snapshot(.zero, pid: 12)) } == nil)
        #expect(target.resolve { _ in .present(snapshot(.zero, id: 8)) } == nil)
        let bad = snapshot(.init(x: 0, y: 1, width: 5, height: -3))
        #expect(target.resolve { _ in .present(bad) } == nil)
        let hidden = WindowSnapshot(windowId: 7, pid: 11, frame: .zero,
                                    level: 0, tags: 0, attributes: 0, parentId: 0)
        #expect(!hidden.isDocument)
        #expect(target.resolve { _ in .present(hidden) } == hidden)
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

    @Test static func overlappingDisplaysStillOfferAParkingCorner() throws {
        // The lower displays share both bottom corners. Neither corner
        // of the top display is safe, even before any vertical clamp.
        let screens = [
            CGRect(x: 100, y: 0, width: 800, height: 600),
            CGRect(x: 0, y: 600, width: 1000, height: 800),
            CGRect(x: 0, y: 620, width: 1000, height: 780)
        ].enumerated().map { id, frame in
            ScreenInfo(screenId: id, frame: frame, uuid: "u\(id)", name: "s\(id)", role: .primary)
        }
        let frame = CGRect(x: 150, y: 50, width: 400, height: 300)
        let window = try assignment(frame).target
        var parking = Parking()
        guard case let .move(target, _, _) = parking.plan(window, from: frame, screens: screens) else {
            Issue.record("A visible window needs a parking target.")
            return
        }
        #expect(target.size == frame.size)
        #expect(parking.plan(window, from: target, screens: screens) == .alreadyParked)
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

    @Test static func singleAndNonStagedBatchShareCoreWriteOrder() throws {
        let target = CGRect(x: 700, y: 20, width: 300, height: 500)
        let a = try assignment(target)
        for previous in [
            CGRect(x: 0, y: 0, width: 300, height: 500),
            CGRect(x: 0, y: 0, width: 299.5, height: 499.5),
            CGRect(x: 0, y: 0, width: 299.25, height: 500),
            CGRect(x: 0, y: 0, width: 300, height: 499.25),
            CGRect(x: 0, y: 0, width: 302, height: 500),
        ] {
            var batchWrites: [FramePlan.Write] = []
            FramePlan.forEachWrite(in: [(FramePlan(a, current: previous, screens: row), 7)]) {
                _, _, _, write in batchWrites.append(write)
            }
            let single = try #require(AXFrameAttribute.movement(to: target, resizeFrom: previous))
            let names = batchWrites.map { AXFrameAttribute($0, for: target)?.name }
            #expect(names == single.map(\.name) + [kAXSizeAttribute])
        }
        var emptyCalls = 0
        FramePlan.forEachWrite(in: [(FramePlan, UInt32)]()) { _, _, _, _ in emptyCalls += 1 }
        #expect(emptyCalls == 0)
    }

    @Test static func delayedReadbackRequiresBothIdentifiers() throws {
        let want = CGRect(x: -225.5, y: 20.75, width: 600.5, height: 480)
        let a = try assignment(want)
        let smaller = CGRect(x: -225.5, y: 21.25, width: 579.5, height: 478.5)
        #expect(a.delta(smaller).compactDescription == "(0,0.5,-21,-1.5)")
        #expect(a.reverify(snapshot(.init(x: 0, y: 1, width: 5, height: -3))) == nil)
        #expect(a.reverify(snapshot(want, pid: 12)) == nil)
        #expect(a.reverify(snapshot(want, id: 8)) == nil)
        for component in [\CGRect.origin.x, \.origin.y, \.size.width, \.size.height] {
            for delta: CGFloat in [-1.5, -1.25, 0, 1.25, 1.5] {
                var actual = want
                actual[keyPath: component] += delta
                #expect(a.delta(actual).matches == (abs(delta) < 1.5))
                guard case let .windowFrameDefied(assignment, observed) = a.reverify(snapshot(actual))
                else {
                    Issue.record("Both a late success and a refusal must reach the repair owner.")
                    continue
                }
                #expect(assignment.windowId == 7 && assignment.pid == 11)
                #expect(assignment.frame == want && observed == actual)
            }
        }
    }

    @Test static func assignmentKeepsItsFlatWireIdentity() throws {
        let frame = CGRect(x: -3, y: 7.5, width: 0, height: 14)
        let original = try assignment(frame, id: .max, pid: .max)
        let data = try JSONEncoder().encode(original)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["windowId", "pid", "frame"])
        let copy = try JSONDecoder().decode(FrameAssignment.self, from: data)
        #expect(copy.target == original.target && copy.frame == frame)
    }

    @Test static func aStaleAssignmentCannotCancelTheNewOwnersWatch() throws {
        let frame = CGRect(x: 5, y: 10, width: 160, height: 120)
        var parking = Parking()
        let new = try assignment(frame, pid: 12).target
        let old = try assignment(frame).target
        let watch = parking.watch(new, .park)
        parking.placed(old)
        #expect(parking.current(watch) != nil)
        // Failed resolution schedules a delayed observation even for a
        // stale placement. It must not replace the new owner's hide watch.
        let stale = parking.watch(old, .place)
        #expect(parking.current(watch) != nil)
        parking.finish(stale)
        #expect(parking.current(watch) != nil)
        parking.placed(new)
        #expect(parking.current(watch) == nil)
    }

    @Test static func rapidSwitchesRetireOnlyObsoleteFrameChecks() throws {
        let frame = CGRect(x: 0, y: 30, width: 3440, height: 1410)
        let target = try assignment(frame).target
        let other = try assignment(frame, pid: 12).target
        var parking = Parking()
        let first = parking.watch(target, .place)
        parking.shown(target)
        parking.hiding(other)
        #expect(parking.current(first) != nil)
        parking.hiding(target) // even if the window is already off screen
        #expect(parking.current(first) == nil)
        let hidden = parking.watch(target, .park)
        parking.hiding(target)
        #expect(parking.current(hidden) != nil)
        parking.placed(target)
        let second = parking.watch(target, .place)
        parking.finish(first)
        #expect(parking.current(first) == nil && parking.current(hidden) == nil)
        #expect(parking.current(second) != nil)
        parking.placed(target)
        #expect(parking.current(second) == nil)
        let last = parking.watch(target, .place)
        parking.retired(target)
        #expect(parking.current(last) == nil)
    }

    @Test static func aRepeatedHideCanSeeAnEscapeBeforeTheTimerFires() throws {
        let frame = CGRect(x: 1100, y: 100, width: 400, height: 300)
        let visible = try assignment(frame).target
        var parking = Parking()
        let initial = parking.plan(visible, from: frame, screens: row)
        guard case let .move(corner, _, false) = initial else {
            Issue.record("A first hide needs the ordinary parking corner.")
            return
        }
        let old = parking.watch(visible, .park)
        #expect(parking.plan(visible, from: corner, screens: row) == .alreadyParked)
        parking.finish(old)
        #expect(parking.plan(visible, from: frame, screens: row) == initial)
        let current = parking.watch(visible, .park)
        parking.hiding(visible)
        let escaped = parking.plan(visible, from: frame, screens: row)
        guard case let .move(fallback, _, true) = escaped else {
            Issue.record("The same window came back during its watch. A repeated hide must use the free edge.")
            return
        }
        #expect(fallback != corner)
        #expect(isAlreadyParked(fallback.offsetBy(dx: 0, dy: -500), screens: row))
        parking.finish(current)
        #expect(parking.plan(visible, from: frame, screens: row) == escaped)
    }

    @Test static func onlyTheCurrentHideCanMoveAWindowAgain() throws {
        let frame = CGRect(x: 1100, y: 100, width: 400.25, height: 300.5)
        let first = try assignment(frame).target
        let replacement = try assignment(frame, pid: 12).target
        var parking = Parking()
        func resolve(_ watch: Parking.Watch, _ seen: WindowSnapshot) -> WindowSnapshot? {
            parking.current(watch)?.resolve { _ in .present(seen) }
        }
        let old = parking.watch(first, .park)
        #expect(resolve(old, snapshot(frame, pid: 12)) == nil)
        #expect(resolve(old, snapshot(frame, id: 8)) == nil)
        parking.shown(replacement)
        #expect(parking.current(old) == first)
        parking.shown(first)
        #expect(resolve(old, snapshot(frame)) == nil)
        let current = parking.watch(first, .park)
        #expect(resolve(old, snapshot(frame)) == nil)
        parking.finish(old)
        #expect(parking.current(current) == first)

        let corner = CGRect(origin: CGPoint(x: 1999, y: 799), size: frame.size)
        let ordinary = Parking.Plan.move(target: corner, screen: row[1].frame, stray: false)
        #expect(parking.plan(first, from: frame, screens: []) == .noScreen)
        #expect(parking.plan(first, from: corner, screens: row) == .alreadyParked)
        #expect(resolve(current, snapshot(frame))?.frame == frame)
        let retried = parking.plan(first, from: frame, screens: row)
        parking.finish(current)
        #expect(parking.plan(first, from: frame, screens: row) == retried)
        #expect(parking.current(current) == nil)
        #expect(parking.plan(replacement, from: frame, screens: row) == ordinary)
        guard case .move(let safe, _, true) = parking.plan(first, from: frame, screens: row) else {
            Issue.record("The window that came back needs a free edge on later hides.")
            return
        }
        #expect(safe.size == frame.size && safe.origin.y == 799)
        parking.retired(first)
        #expect(parking.plan(first, from: frame, screens: row) == ordinary)
        #expect(safe.origin.x == -399.25 || safe.origin.x == 2999)
        #expect(isAlreadyParked(safe.offsetBy(dx: 0, dy: -500), screens: row))
    }
}
