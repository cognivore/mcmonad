@testable import MCWindowServer
import Testing

enum SkyLightEventChecks {
    @Test static func requiredSymbolsUseTheFirstAvailableSpelling() throws {
        var lookups = [String]()
        let direct = try SkyLightSymbol.resolve { name in
            lookups.append(name)
            return name
        }
        #expect(direct.count == 21)
        #expect(!direct.values.contains("SLSGetWindowBounds"))
        #expect(lookups.count == direct.count)
        #expect(direct[.SLSUnregisterConnectionNotifyProc] == "SLSUnregisterConnectionNotifyProc")
        #expect(direct[.SLSUnregisterNotifyProc] == "SLSUnregisterNotifyProc")

        let legacy = try SkyLightSymbol.resolve { $0.hasPrefix("SLSUnregister") ? nil : $0 }
        #expect(legacy[.SLSUnregisterConnectionNotifyProc] == "SLSRemoveConnectionNotifyProc")
        #expect(legacy[.SLSUnregisterNotifyProc] == "SLSRemoveNotifyProc")
    }

    @Test static func anIncompleteFrameworkReportsAllMissingFunctions() {
        let missing: Set = ["SLSMainConnectionID", "SLSUnregisterNotifyProc", "SLSRemoveNotifyProc", "SLSSpaceGetType"]
        do {
            _ = try SkyLightSymbol.resolve { missing.contains($0) ? nil : $0 }
            Issue.record("An incomplete SkyLight table reached the binding step")
        } catch {
            #expect(error.names == [
                "SLSMainConnectionID", "SLSUnregisterNotifyProc or SLSRemoveNotifyProc", "SLSSpaceGetType",
            ])
        }
    }

    @Test static func unalignedCallbacksRequireEveryFieldAndAllowTrailingBytes() throws {
        let space: UInt64 = 0x8877_6655_4433_2211
        let window: UInt32 = 0xFFFF_FFFE
        let cases: [(type: UInt32, size: Int, event: CGSWindowEvent)] = [
            (1325, 12, .created(windowId: window, spaceId: space)),
            (1326, 12, .destroyed(windowId: window, spaceId: space)),
            (804, 4, .closed(windowId: window)),
            (806, 4, .frameChanged(windowId: window)),
            (807, 4, .frameChanged(windowId: window)),
            (1322, 4, .titleChanged(windowId: window)),
            (1508, 4, .frontAppChanged(pid: -2)),
        ]

        try withUnsafeTemporaryAllocation(byteCount: 14, alignment: 8) { buffer in
            // A byte of padding on either side of the 12-byte macOS record.
            buffer.copyBytes(from: [
                0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
                0xFE, 0xFF, 0xFF, 0xFF, 0,
            ])
            let base = try #require(buffer.baseAddress)
            for (type, size, event) in cases {
                let data = base.advanced(by: 13 - size)
                #expect(DecodedSkyLightEvent.decode(type, data: nil, length: size) == .malformed)
                for length in -1..<size {
                    #expect(DecodedSkyLightEvent.decode(type, data: data, length: length) == .malformed)
                }
                for length in size...size + 1 {
                    #expect(DecodedSkyLightEvent.decode(type, data: data, length: length) == .event(event))
                }
            }
        }
    }

    @Test static func unknownEventsAndTheSubscriptionMaskIgnoreMissingData() {
        #expect(CGSEventType(rawValue: .max) == nil)
        for type: UInt32 in [0, 12345, .max] {
            #expect(DecodedSkyLightEvent.decode(type, data: nil, length: 0) == .ignored)
        }
    }

    @Test static func notificationFailureKeepsTheNativeStatus() throws {
        try RegistrationFailure.check(0)
        do {
            try RegistrationFailure.check(-101)
            Issue.record("A rejected subscription was treated as active")
        } catch {
            guard case .refused(-101) = error else {
                Issue.record("Expected original notification status -101, got \(error)")
                return
            }
            #expect(error.description.contains("-101"))
        }
    }

    @Test static func oneWakePerBatchAndOneSlotPerLiveFrame() {
        var batch = SkyLightBatch()
        let input: [CGSWindowEvent] = [
            .frameChanged(windowId: 1), .titleChanged(windowId: 1), .frameChanged(windowId: 1),
            .frameChanged(windowId: 2), .frontAppChanged(pid: 8), .frameChanged(windowId: 3),
            .closed(windowId: 1), .destroyed(windowId: 2, spaceId: 1),
            .created(windowId: 2, spaceId: 2), .frameChanged(windowId: 2), .frameChanged(windowId: 3),
        ]
        for (index, event) in input.enumerated() {
            #expect(batch.append(event) == (index == 0))
        }
        #expect(batch.take().compactMap { $0 } == [
            .titleChanged(windowId: 1), .frontAppChanged(pid: 8), .frameChanged(windowId: 3),
            .closed(windowId: 1), .destroyed(windowId: 2, spaceId: 1),
            .created(windowId: 2, spaceId: 2), .frameChanged(windowId: 2),
        ])
    }

    @MainActor @Test static func registrationUsesOriginalConnectionAndRetainsFailedCleanup() {
        var attached: [CGSEventType: Int32] = [:]
        var failRemove = true
        var installs = 0
        let observer = SkyLightEventObserver { (action, event, cid) throws(RegistrationFailure) in
            #expect(event.rawValue != UInt32.max)
            switch action {
            case .install:
                installs += 1
                if cid == 0 { throw .noConnection }
                if event == .windowResized { throw .refused(42) }
                #expect(attached[event] == nil)
                attached[event] = cid
            case .remove:
                #expect(attached[event] == cid)
                if event == .windowClosed, failRemove {
                    failRemove = false
                    throw .refused(43)
                }
                attached[event] = nil
            }
        }
        let title = CGSWindowEvent.titleChanged(windowId: 11)
        var received: [CGSWindowEvent] = []
        observer.start(on: 0) { _ in Issue.record("No callbacks were registered") }
        #expect(!observer.enqueue(title))
        observer.start(on: 1) { received.append($0) }
        observer.start(on: 2) { _ in Issue.record("Duplicate start replaced the listener") }
        #expect(installs == 14 && attached.count == 6)
        #expect(observer.enqueue(title))
        observer.stop()
        #expect(attached == [.windowClosed: 1])
        observer.drain()
        #expect(!observer.enqueue(title) && received.isEmpty)
        observer.start(on: 2) { received.append($0) }
        #expect(installs == 20 && attached[.windowClosed] == 1 && attached[.windowMoved] == 2)
        #expect(observer.enqueue(title))
        observer.drain()
        #expect(received == [title])
        observer.stop()
        #expect(attached.isEmpty)
    }

    @MainActor @Test static func aRestartDuringDeliveryCannotRedirectTheRemainingBatch() {
        let observer = SkyLightEventObserver { _, _, _ in }
        var deliveries = 0
        observer.start(on: 12) { _ in
            deliveries += 1
            observer.stop()
            observer.start(on: 12) { _ in Issue.record("Old event reached replacement listener") }
        }
        #expect(observer.enqueue(.closed(windowId: 2)))
        #expect(!observer.enqueue(.closed(windowId: 3)))
        observer.drain()
        #expect(deliveries == 1)
        observer.stop()
    }

    @MainActor @Test static func simultaneousCallbacksShareOneWakeup() async {
        let observer = SkyLightEventObserver { _, _, _ in }
        var frames: [UInt32] = []
        var titles: [UInt32] = []
        observer.start(on: 11) { event in
            if case let .frameChanged(id) = event { frames.append(id) }
            if case let .titleChanged(id) = event { titles.append(id) }
        }
        let wakes = await withTaskGroup(of: Int.self) { tasks in
            for worker in UInt32(0)..<8 {
                tasks.addTask {
                    var requested = 0
                    for i in UInt32(0)..<32 {
                        if observer.enqueue(.frameChanged(windowId: i)) { requested += 1 }
                        if observer.enqueue(.titleChanged(windowId: 32 * worker + i)) { requested += 1 }
                    }
                    return requested
                }
            }
            var total = 0
            for await count in tasks { total += count }
            return total
        }
        #expect(wakes == 1)
        observer.drain()
        observer.drain()
        #expect(frames.sorted() == Array(0..<UInt32(32)))
        #expect(titles.sorted() == Array(0..<UInt32(256)))
        observer.stop()
    }
}
