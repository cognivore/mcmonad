import ApplicationServices
import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

enum AXWindowChecks {
    @Test static func bothKeyWindowRecordsAndTheirNativeResultsSurviveAFailure() {
        for statuses: (OSStatus, OSStatus) in [(0, 0), (-50, 0), (0, -600), (-50, -600)] {
            var records = [[UInt8]]()
            let result = WindowFocus.makeKeyWindow(0xFE010203) { bytes in
                records.append(bytes)
                return records.count == 1 ? statuses.0 : statuses.1
            }
            #expect(result.first == statuses.0 && result.second == statuses.1)
            let expected = [UInt8(1), 2].map { kind in
                var event = [UInt8](repeating: 0, count: 248)
                event[4] = 248
                event[8] = kind
                event[32..<48] = ArraySlice(repeating: 255, count: 16)
                event[58] = 16
                event[60..<64] = [3, 2, 1, 254]
                return event
            }
            #expect(records == expected)
        }
    }

    @Test static func titlesStayWithTheirObserver() throws {
        let target = try #require(WindowTarget(observed: (7, 11)))
        let number = kCGWindowNumber as String, owner = kCGWindowOwnerPID as String, name = kCGWindowName as String
        var fallback = 0
        var answer = AXBatch(names: [kAXTitleAttribute], values: ["Found" as NSString])
        func event(_ record: [String: Any]?) -> IPCEvent? {
            target.titleChange(describe: { id in
                #expect(id == 7)
                return record
            }, read: { id, pid in
                #expect(id == 7 && pid == 11)
                fallback += 1
                return answer
            })
        }
        func expectTitle(_ record: [String: Any]?, _ expected: String?) {
            guard case .windowTitleChanged(target, let title) = event(record) else {
                Issue.record("A title change for the same owner was lost")
                return
            }
            #expect(title == expected)
        }
        expectTitle([number: 7, owner: 11, name: "Current"], "Current")
        expectTitle([number: 7, owner: 11, name: ""], "")
        #expect(event([number: 7, owner: 12, name: "Unrelated"]) == nil)
        #expect(event([number: 8, owner: 11]) == nil)
        #expect(event([number: 7]) == nil)
        #expect(event([number: 7, owner: 11.5]) == nil)
        #expect(fallback == 0)
        expectTitle([number: 7, owner: 11], "Found")
        expectTitle(nil, "Found")
        answer = AXBatch(names: [kAXTitleAttribute], values: [NSNull()])
        expectTitle(nil, nil)
        answer = nil
        #expect(event(nil) == nil)
        #expect(fallback == 4)
    }

    @MainActor @Test static func retiredObserverCannotReportIntoAReusedPid() async {
        var notices: [UInt32] = []
        func tracker() -> AXFocusTracker {
            AXFocusTracker(pid: 17) { target in
                #expect(target.pid == 17)
                notices.append(target.windowId)
            }
        }
        let held = tracker()
        let inFlight = held.enqueue(9)
        held.stop()
        var active = tracker()
        weak var retired: AXFocusTracker?
        retired = active
        let stale = active.enqueue(11)
        active = tracker()
        #expect(retired == nil)
        await active.enqueue(0).value
        let current = active.enqueue(22)
        await inFlight.value
        await stale.value
        await current.value
        withExtendedLifetime((held, active)) { #expect(notices == [22]) }
    }

    @MainActor @Test static func enrollingAppsReportsOnlyTheFrontmostWindow() {
        let owners = (1...36).map(pid_t.init)
        for order in [owners, owners.reversed()] {
            var reads = [pid_t]()
            let reports = order.compactMap { pid in
                AXFocusTracker.initialFocus(pid, frontmost: { 17 }) {
                    reads.append(pid)
                    return UInt32(pid + 100)
                }
            }
            #expect(reads == [17])
            #expect(reports == [117])
        }
    }

    @MainActor @Test static func enrollmentDiscardsAMissingOrSupersededFocus() {
        let missing = AXFocusTracker.initialFocus(3, frontmost: { nil }) {
            Issue.record("An app without the keyboard must not be queried for initial focus")
            return 5
        }
        #expect(missing == nil)
        #expect(AXFocusTracker.initialFocus(3, frontmost: { 3 }, read: { nil }) == nil)
        var active: pid_t = 3
        let stale = AXFocusTracker.initialFocus(3, frontmost: { active }) {
            active = 4
            return 5
        }
        #expect(stale == nil)
    }

    @Test static func stagingAndSizingUseTheRightAXAttributes() throws {
        let target = CGRect(x: 650, y: 30, width: 540, height: 900)
        let staging = CGPoint(x: -38, y: 0.25)
        let position = try #require(AXFrameAttribute(.position(staging), for: target))
        let size = try #require(AXFrameAttribute(.size, for: target))
        #expect(position.source == .cmdAxPos && position.name == kAXPositionAttribute)
        #expect(size.source == .cmdAxSize && size.name == kAXSizeAttribute)
        let staged = CGRect(origin: staging, size: target.size)
        #expect(position.rect == staged && size.rect == target)
        #expect(AXWindowService.decodeFrame(position: position.value, size: size.value) == staged)
    }

    @Test static func aMoveNeverWritesTheWindowSize() throws {
        let frame = CGRect(x: 9, y: 6, width: 400, height: 300)
        func writes(_ previous: CGRect?) throws -> [String] {
            try #require(AXFrameAttribute.movement(to: frame, resizeFrom: previous)).map(\.name)
        }
        #expect(try writes(nil) == [kAXPositionAttribute])
        #expect(try writes(frame) == [kAXSizeAttribute, kAXPositionAttribute])
        #expect(try writes(frame.insetBy(dx: 4, dy: 5)) == [kAXPositionAttribute, kAXSizeAttribute])
    }

    @Test static func singleWindowGrowthAndAdmission() throws {
        let window = try #require(WindowTarget(observed: (7, getpid())))
        let frame = CGRect(x: -1, y: 12, width: 800, height: 600)
        #expect(FramePlan.Resize(frame, from: nil) == .sizeFirst)
        #expect(FramePlan.Resize(frame, from: frame.insetBy(dx: 0.25, dy: 0.25)) == .sizeFirst)
        #expect(FramePlan.Resize(frame, from: frame.insetBy(dx: 0.5, dy: -100)) == .positionFirst)
        #expect(FramePlan.Resize(frame, from: frame.insetBy(dx: -100, dy: 0.5)) == .positionFirst)
        // CGRect.width normalises a negative extent. The raw size must
        // reject it before any AX lookup or change to the application's UI.
        for value in [CGFloat.zero, -1, .infinity, .nan] {
            for target in [CGRect(x: 1, y: 2, width: value, height: 3),
                           CGRect(x: 1, y: 2, width: 3, height: value)] {
                let rejected = AXWindowService.move(window, to: target)
                #expect(rejected == .invalid)
            }
        }
    }

    @Test static func enhancedUISuppressionDeduplicatesAndAlwaysRestores() {
        struct ProbeError: Error, Equatable {}
        func pid(of app: AXUIElement) -> pid_t {
            var owner: pid_t = 0
            #expect(AXUIElementGetPid(app, &owner) == .success)
            return owner
        }

        let states: [pid_t: AXAttribute] = [
            11: AXAttribute(kCFBooleanTrue),
            22: AXAttribute(kCFBooleanFalse),
            33: AXAttribute(NSNumber(value: 1)),
            44: AXAttribute(kCFBooleanTrue, status: .apiDisabled),
            55: AXAttribute(nil, status: .noValue),
            66: AXAttribute(kCFBooleanTrue),
        ]
        var reads: [pid_t] = []
        var events: [String] = []
        var cleared: [pid_t: AXUIElement] = [:]

        let result = AXWindowService.withoutEnhancedUserInterface(
            pids: [11, 22, 11, 33, 44, 55, 66, 22, 66],
            read: { app in
                let owner = pid(of: app)
                reads.append(owner)
                return states[owner] ?? AXAttribute(nil, status: .noValue)
            },
            write: { app, enabled in
                let owner = pid(of: app), flag = CFBooleanGetValue(enabled)
                if !flag {
                    cleared[owner] = app
                } else {
                    #expect(cleared[owner] === app)
                }
                events.append("\(owner):\(flag)")
            }
        ) {
            events.append("body")
            return 42
        }

        #expect(result == 42)
        #expect(reads == [11, 22, 33, 44, 55, 66])
        #expect(events == ["11:false", "66:false", "body", "11:true", "66:true"])

        var thrownEvents: [String] = []
        #expect(throws: ProbeError()) {
            try AXWindowService.withoutEnhancedUserInterface(
                pids: [11, 11],
                read: { _ in AXAttribute(kCFBooleanTrue) },
                write: { app, enabled in thrownEvents.append("\(pid(of: app)):\(CFBooleanGetValue(enabled))") }
            ) {
                thrownEvents.append("throw")
                throw ProbeError()
            }
        }
        #expect(thrownEvents == ["11:false", "throw", "11:true"])

        var emptyTouches = 0
        let empty = AXWindowService.withoutEnhancedUserInterface(
            pids: [] as [pid_t],
            read: { _ in emptyTouches += 1; return AXAttribute(kCFBooleanTrue) },
            write: { _, _ in emptyTouches += 1 }
        ) { "ok" }
        #expect(empty == "ok" && emptyTouches == 0)
    }

    @Test static func attributesRejectWrongTypesAndFailedReads() throws {
        let element = AXUIElementCreateApplication(getpid())
        let title = "example" as CFString
        #expect(AXAttribute(title).string == "example")
        #expect(AXAttribute(title).element == nil)
        #expect(AXAttribute([element] as CFArray).elements?.first === element)
        #expect(AXAttribute([] as CFArray).elements?.isEmpty == true)
        #expect(AXAttribute([element, NSNull()] as CFArray).elements == nil)
        #expect(AXAttribute([title] as CFArray).elements == nil)
        #expect(AXAttribute([element] as CFArray, status: .cannotComplete).elements == nil)
        #expect(AXAttribute(nil, status: .noValue).children?.isEmpty == true)
        #expect(AXAttribute(nil, status: .attributeUnsupported).children?.isEmpty == true)
        #expect(AXAttribute(nil, status: .cannotComplete).children == nil)
        #expect(AXAttribute([NSNull()] as CFArray).children == nil)
        #expect(AXAttribute(NSNumber(value: 0)).number == 0)
        #expect(AXAttribute(kCFBooleanFalse).number == nil)
        #expect(AXAttribute(title, status: .cannotComplete).string == nil)
        #expect(AXAttribute(element, status: .invalidUIElement).element == nil)
        #expect(AXAttribute(kCFBooleanTrue).isTrue)
        #expect(!AXAttribute(kCFBooleanFalse).isTrue)
        #expect(!AXAttribute(NSNumber(value: 1)).isTrue)
        #expect(!AXAttribute(kCFBooleanTrue, status: .apiDisabled).isTrue)
        var error = AXError.noValue
        let box = try #require(AXValueCreate(.axError, &error))
        for value in [box as AnyObject, title as AnyObject, NSNull()] {
            let usable = AXAttribute(value).usableButton { _ in
                Issue.record("Only a button element can be queried for its enabled state")
                return AXAttribute(kCFBooleanTrue)
            }
            #expect(!usable)
        }
    }

    @Test static func perAttributeErrorsDoNotSupplyAWindowControl() throws {
        for status in [AXError.noValue, .attributeUnsupported, .cannotComplete, .invalidUIElement] {
            var code = status
            let box = try #require(AXValueCreate(.axError, &code))
            let batch = try #require(AXBatch(names: [kAXCloseButtonAttribute], values: [box]))
            #expect(batch[kAXCloseButtonAttribute].status == status)
            #expect(batch[kAXCloseButtonAttribute].element == nil)
            #expect(AXAttribute(box, status: .apiDisabled).status == .apiDisabled)
            let info = AXWindowService.describe(batch, windowId: 7, pid: 3, appName: nil, bundleId: nil)
            #expect(!info.hasCloseButton)
        }
        let button = AXUIElementCreateApplication(getpid())
        for value in [button as AnyObject, "not a button" as NSString, NSNull()] {
            let batch = try #require(AXBatch(names: [kAXCloseButtonAttribute], values: [value]))
            let info = AXWindowService.describe(batch, windowId: 7, pid: 3, appName: nil, bundleId: nil)
            #expect(info.hasCloseButton == (value === button))
        }
    }

    @Test static func batchMatchesNamesAndKeepsSlowWindowsResizable() throws {
        let window = AXUIElementCreateApplication(getpid())
        let names = [kAXZoomButtonAttribute, kAXTitleAttribute, kAXFullScreenButtonAttribute, kAXRoleAttribute]
        let values: [AnyObject] = [window, "" as NSString, window, kAXWindowRole as NSString]
        #expect(AXBatch(names: names, values: Array(values.dropLast())) == nil)
        #expect(AXBatch(names: names, values: values + [window]) == nil)
        let batch = try #require(AXBatch(names: names, values: values))
        #expect(batch.frame == nil)
        #expect(batch[kAXTitleAttribute].string == "")
        #expect(batch[kAXSubroleAttribute].status == .noValue)
        let answers = [
            (AXAttribute(kCFBooleanTrue), true), (AXAttribute(kCFBooleanFalse), false),
            (AXAttribute(nil, status: .cannotComplete), true), (AXAttribute(nil, status: .noValue), false),
        ]
        for (answer, capable) in answers {
            let info = AXWindowService.describe(batch, windowId: 7, pid: 3, appName: nil, bundleId: nil) { _ in answer }
            #expect(info.isDialog && !info.hasCloseButton)
            #expect(info.hasFullscreenButton == capable)
            #expect(info.isFixedSize != capable)
            #expect(info.title == "" && info.frame == .zero)
        }
        let full = try #require(AXBatch(names: names + ["AXFullScreen"], values: values + [true as NSNumber]))
        let info = AXWindowService.describe(full, windowId: 7, pid: 3, appName: nil, bundleId: nil) { _ in
            Issue.record("Native fullscreen itself establishes both capabilities")
            return AXAttribute(kCFBooleanFalse)
        }
        #expect(info.hasFullscreenButton && !info.isFixedSize)
        // NSNumber(1) bridges to Bool, but the AX attribute requires CFBoolean.
        let number = try #require(AXBatch(names: names + ["AXFullScreen"], values: values + [NSNumber(value: 1)]))
        let fixed = AXWindowService.describe(number, windowId: 7, pid: 3, appName: nil, bundleId: nil) { _ in
            AXAttribute(kCFBooleanFalse)
        }
        #expect(!fixed.hasFullscreenButton && fixed.isFixedSize)
    }

    @Test static func nonfiniteOrReversedWindowEdgesNeverReachConsumers() throws {
        for frame in [
            CGRect(x: 0, y: 1, width: -2, height: 3),
            CGRect(x: 0, y: 1, width: 3, height: -2),
            CGRect(x: CGFloat.nan, y: 1, width: 2, height: 3),
            CGRect(x: 1, y: -CGFloat.infinity, width: 2, height: 3),
            CGRect(x: 1, y: 0, width: CGFloat.infinity, height: 3),
            CGRect(x: 1, y: 0, width: 3, height: CGFloat.nan),
            CGRect(x: 1e308, y: 0, width: 1e308, height: 2),
            CGRect(x: 0, y: 1e308, width: 2, height: 1e308),
        ] {
            var point = frame.origin, size = frame.size
            let p = try #require(AXValueCreate(.cgPoint, &point))
            let s = try #require(AXValueCreate(.cgSize, &size))
            #expect(AXWindowService.decodeFrame(position: p, size: s) == nil)
        }
    }

    @Test static func onlyAnAXPointAndSizeYieldAFrame() throws {
        var point = CGPoint(x: -12.5, y: 9), size = CGSize(width: 8, height: 0)
        var error = AXError.cannotComplete
        let p = try #require(AXValueCreate(.cgPoint, &point))
        let s = try #require(AXValueCreate(.cgSize, &size))
        let failure = try #require(AXValueCreate(.axError, &error))
        #expect(AXWindowService.decodeFrame(position: p, size: s) == CGRect(origin: point, size: size))
        for invalid: Any? in [nil, NSNull(), failure] {
            #expect(AXWindowService.decodeFrame(position: invalid, size: s) == nil)
            #expect(AXWindowService.decodeFrame(position: p, size: invalid) == nil)
        }
        #expect(AXWindowService.decodeFrame(position: s, size: p) == nil)
    }

    @MainActor @Test static func diagnoseTheOriginalFailureWithoutRaising() {
        let malformed: [AnyObject] = [AXUIElementCreateApplication(getpid()), NSNull()]
        let cases: [(AXError, CFTypeRef?, AXWindowService.LookupFailure, String)] = [
            (.cannotComplete, nil, .unavailable(.cannotComplete), "ax-cannot-complete"),
            (.apiDisabled, nil, .unavailable(.apiDisabled), "ax-api-disabled"),
            (.success, nil, .malformedList, "ax-invalid-window-list"),
            (.success, malformed as CFArray, .malformedList, "ax-invalid-window-list"),
            (.success, [] as CFArray, .noMatch(count: 0), "no-matching-wid-in-ax-windows"),
        ]
        for (status, payload, expected, tag) in cases {
            var reads = 0
            let lookup = AXWindowService().lookup(windowId: 7, pid: 11, copyWindows: { pid, list in
                #expect(pid == 11)
                reads += 1
                list = payload
                return status
            }, identifier: { _, _ in Issue.record("No readable windows"); return .failure })
            guard case .failure(let cause) = lookup else { Issue.record("Unexpected match"); continue }
            #expect(cause == expected)
            #expect(AXAccess.classifyAXFailure(cause) == tag)
            let result = WindowFocus.raise(lookup) { _ in Issue.record("Raised without a match"); return .failure }
            #expect(result == (expected == .noMatch(count: 0) ? "wid-not-found-among-0" : "ax-windows-failed"))
            #expect(reads == 1)
        }
    }

    @Test static func oneScanPerOwnerWithinASynchronousRead() throws {
        let elements = (0..<6).map { _ in AXUIElementCreateApplication(getpid()) }
        let rows: [(UInt32, AXError)] = [
            (0, .invalidUIElement), (2, .success), (3, .success),
            (2, .success), (1, .cannotComplete), (1, .success)
        ]
        var copies: [pid_t] = []
        var scanned: [pid_t: Int] = [:]
        func read(_ batch: AXWindowService, _ pid: pid_t, _ id: UInt32)
            -> Result<AXUIElement, AXWindowService.LookupFailure> {
            batch.lookup(windowId: id, pid: pid, copyWindows: { owner, value in
                copies.append(owner)
                value = elements as CFArray
                return owner == 33 ? .apiDisabled : .success
            }, identifier: { item, found in
                let index = scanned[pid, default: 0]
                guard index < rows.count, item === elements[index] else {
                    Issue.record("The request rescanned or changed the order of the app's windows")
                    return .failure
                }
                scanned[pid] = index + 1
                found = rows[index].0
                return rows[index].1
            })
        }
        let batch = AXWindowService()
        #expect(try read(batch, 11, 3).get() === elements[2])
        #expect(try read(batch, 22, 2).get() === elements[1])
        #expect(try read(batch, 11, 2).get() === elements[1])
        #expect(scanned == [11: 3, 22: 2])
        #expect(try read(batch, 11, 1).get() === elements[5])
        #expect(try read(batch, 11, 2).get() === elements[1])
        for id: UInt32 in [4, 5] {
            #expect(throws: AXWindowService.LookupFailure.unreadableID(.invalidUIElement, count: 6)) {
                try read(batch, 11, id).get()
            }
            #expect(throws: AXWindowService.LookupFailure.unavailable(.apiDisabled)) {
                try read(batch, 33, id).get()
            }
        }
        #expect(scanned == [11: 6, 22: 2])
        #expect(copies == [11, 22, 33])

        // A later operation cannot use an earlier match.
        let fresh = AXWindowService()
        #expect(throws: AXWindowService.LookupFailure.noMatch(count: 0)) {
            try fresh.lookup(windowId: 2, pid: 11, copyWindows: { owner, value in
                copies.append(owner)
                value = [] as CFArray
                return .success
            }).get()
        }
        #expect(copies == [11, 22, 33, 11])
    }

    @Test static func eachRaiseNeedsAFreshMatchDespiteUnreadableSiblings() {
        // An inert AX reference for this test process. No AX reads or actions reach macOS.
        let element = AXUIElementCreateApplication(getpid())
        var reads = 0, raises = 0
        func attempt(listedID: UInt32, action: AXError) -> String {
            var ids = 0
            let lookup = AXWindowService().lookup(windowId: .max, pid: getpid(), copyWindows: { _, list in
                reads += 1
                list = [element, element] as CFArray
                return .success
            }, identifier: { _, id in
                ids += 1
                id = ids == 1 ? .max : listedID
                return ids == 1 ? .invalidUIElement : .success
            })
            #expect(ids == 2)
            return WindowFocus.raise(lookup) { _ in raises += 1; return action }
        }
        #expect(attempt(listedID: .max, action: .success) == "ok")
        #expect(attempt(listedID: .max, action: .cannotComplete) == "ax-raise-error(\(AXError.cannotComplete.rawValue))")
        #expect(attempt(listedID: 42, action: .success) == "ax-window-id-error(\(AXError.invalidUIElement.rawValue))-among-2")
        #expect(reads == 3 && raises == 2)
    }
}
