import CoreGraphics
import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

@MainActor
final class MouseDragChecks {
    private let handler = MouseDragHandler()
    private let initial = CGRect(x: -500, y: -300, width: 400, height: 200)
    private var underPointer = WindowTarget(observed: (7, 41))
    private var bounds: CGRect?
    private var observed: CGRect?
    private var writes: [CGRect] = []
    private var reads = 0

    private func send(_ type: CGEventType, _ point: CGPoint = .zero, option: Bool = false) -> Bool {
        handler.consume(type, at: point, option: option, hit: { _ in
            underPointer.map { ($0, bounds ?? initial) }
        }, write: { target, frame, hint in
            #expect(target.windowId == 7 && target.pid == 41)
            #expect(hint == (type == .rightMouseDragged ? initial : nil))
            writes.append(frame)
        }, read: { target in
            #expect(target.windowId == 7 && target.pid == 41)
            reads += 1
            return observed
        })
    }

    @Test func hitTestKeepsTheFirstOwnedWindowAtThePoint() throws {
        func row(_ id: UInt32, _ owner: Int32, layer: Int = 0) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner,
             kCGWindowLayer as String: layer, kCGWindowBounds as String: initial.dictionaryRepresentation]
        }
        let windows = [row(1, 99), row(0, 41), row(4, -1), row(2, 42, layer: 1), row(7, 41), row(8, 42)]
        let (target, frame) = try #require(MouseDragHandler.hit(at: initial.origin, in: windows, excluding: 99))
        #expect(target.windowId == 7 && target.pid == 41)
        #expect(frame == initial)
        for key in [kCGWindowNumber, kCGWindowOwnerPID, kCGWindowLayer] {
            var bad = row(7, 41)
            bad[key as String] = NSNumber(value: key != kCGWindowLayer)
            #expect(MouseDragHandler.hit(at: initial.origin, in: [bad], excluding: 99) == nil)
        }
        var backToFront = row(7, 41)
        let negative = CGRect(x: 30, y: 20, width: -40, height: 20)
        backToFront[kCGWindowBounds as String] = negative.dictionaryRepresentation
        #expect(MouseDragHandler.hit(at: .init(x: 5, y: 25), in: [backToFront], excluding: 99) == nil)
        let outside = CGPoint(x: initial.maxX, y: initial.midY)
        #expect(MouseDragHandler.hit(at: outside, in: windows, excluding: 99) == nil)
    }

    @Test func cornerSelectionAndSizeFloor() {
        let cases: [(CGPoint, CGFloat, CGFloat, CGRect)] = [
            (.init(x: -301, y: -201), 20, -30, CGRect(x: -480, y: -330, width: 380, height: 230)),
            (.init(x: -300, y: -201), 20, -30, CGRect(x: -500, y: -330, width: 420, height: 230)),
            (.init(x: -301, y: -200), 20, -30, CGRect(x: -480, y: -300, width: 380, height: 170)),
            (.init(x: -300, y: -200), 20, -30, CGRect(x: -500, y: -300, width: 420, height: 170)),
            (.init(x: -490, y: -290), 350, 160, CGRect(x: -150, y: -140, width: 100, height: 100)),
            (.init(x: -120, y: -120), -300, -100, CGRect(x: -500, y: -300, width: 100, height: 100))
        ]
        for (start, dx, dy, expected) in cases {
            #expect(send(.rightMouseDown, start, option: true))
            #expect(!send(.leftMouseDragged))
            #expect(!send(.leftMouseUp))
            #expect(send(.rightMouseDragged, CGPoint(x: start.x + dx, y: start.y + dy)))
            #expect(writes.last == expected)
            #expect(send(.rightMouseUp))
            #expect(!send(.rightMouseUp))
        }
        #expect(writes.count == cases.count)
        #expect(reads == 2 * cases.count)
    }

    @Test func moveUsesOriginalOwnerAndPublishesOnlyObservedGeometry() {
        var completed: [CGRect] = []
        handler.onDragCompleted = { target, frame in
            #expect(target.windowId == 7 && target.pid == 41)
            completed.append(frame)
        }
        #expect(!send(.leftMouseDown))
        #expect(!send(.leftMouseDragged))
        bounds = initial.insetBy(dx: -5, dy: -5)
        observed = initial
        #expect(send(.leftMouseDown, initial.origin, option: true))
        underPointer = WindowTarget(observed: (7, 99))
        #expect(!send(.rightMouseDragged))
        #expect(!send(.rightMouseUp))
        #expect(send(.leftMouseDragged, CGPoint(x: -450, y: -350)))
        #expect(send(.leftMouseDragged, CGPoint(x: -480, y: -280)))
        #expect(writes == [CGRect(x: -450, y: -350, width: 400, height: 200),
                           CGRect(x: -480, y: -280, width: 400, height: 200)])
        let actual = CGRect(x: -480, y: -279, width: 399, height: 199)
        observed = actual
        #expect(send(.leftMouseUp))
        #expect(!send(.leftMouseUp))
        #expect(!send(.leftMouseDragged))
        underPointer = WindowTarget(observed: (7, 41))
        observed = nil
        #expect(send(.rightMouseDown, initial.origin, option: true))
        #expect(send(.rightMouseUp))
        #expect(reads == 4)
        #expect(completed == [actual])
    }

    @Test func interruptionAndMissedHitPassThrough() {
        #expect(send(.leftMouseDown, initial.origin, option: true))
        handler.cancel()
        #expect(!send(.leftMouseDragged))
        #expect(!send(.leftMouseUp))
        #expect(send(.rightMouseDown, initial.origin, option: true))
        handler.cancel()
        #expect(!send(.rightMouseDragged))
        #expect(!send(.rightMouseUp))
        underPointer = nil
        #expect(!send(.rightMouseDown, option: true))
        #expect(!send(.rightMouseUp))
        #expect(writes.isEmpty && reads == 2)
    }

    @Test func clickRegistrationPreservesEventOrderAndNeverConsumes() async {
        var signals = 0
        let clicks = MouseTap(.clicks { signals += 1 })
        let drags = MouseTap(.drag(handler))
        #expect(clicks.options == .listenOnly && drags.options == .defaultTap)
        let downs: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let gestures: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp,
                                       .rightMouseDown, .rightMouseDragged, .rightMouseUp]
        #expect(clicks.mask == downs.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) })
        #expect(drags.mask == gestures.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) })
        for type: CGEventType in [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                  .tapDisabledByUserInput, .tapDisabledByTimeout] {
            #expect(!clicks.handle(type, at: .zero, option: true))
        }
        #expect(signals == 0)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(signals == 3)
    }

    @Test func aNewDownRetiresAMissedReleaseForTheSameButton() {
        for (down, moved, up) in [
            (CGEventType.leftMouseDown, CGEventType.leftMouseDragged, CGEventType.leftMouseUp),
            (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        ] {
            underPointer = WindowTarget(observed: (7, 41))
            #expect(send(down, initial.origin, option: true))
            #expect(!send(down))
            #expect(!send(moved))
            #expect(!send(up))
            #expect(send(down, initial.origin, option: true))
            underPointer = nil
            #expect(!send(down, option: true))
            #expect(!send(moved))
            #expect(!send(up))
        }
        #expect(writes.isEmpty)
    }

    @Test func retiringTheGrabbedOwnerStopsFurtherWrites() throws {
        #expect(send(.leftMouseDown, initial.origin, option: true))
        handler.retired(try #require(WindowTarget(observed: (7, 40))))
        handler.retired(try #require(WindowTarget(observed: (8, 41))))
        #expect(send(.leftMouseDragged, initial.origin))
        handler.retired(try #require(WindowTarget(observed: (7, 41))))
        #expect(!send(.leftMouseDragged))
        #expect(!send(.leftMouseUp))
        #expect(writes == [initial])
    }

    @Test func aDifferentButtonCannotCancelTheOngoingGesture() {
        #expect(send(.leftMouseDown, initial.origin, option: true))
        #expect(!send(.rightMouseDown))
        #expect(!send(.rightMouseUp))
        #expect(send(.leftMouseDragged, initial.origin))
        #expect(send(.leftMouseUp))
        #expect(writes == [initial])
    }

    @Test func disabledTapCancelsAnInProgressGesture() {
        let tap = MouseTap(.drag(handler))
        for reason: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
            #expect(send(.rightMouseDown, initial.origin, option: true))
            #expect(!tap.handle(reason, at: .zero, option: false))
            #expect(!send(.rightMouseDragged))
            #expect(!send(.rightMouseUp))
        }
        #expect(writes.isEmpty)
    }
}
