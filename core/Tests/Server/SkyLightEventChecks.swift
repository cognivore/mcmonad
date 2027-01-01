@testable import MCWindowServer
import Testing

enum SkyLightEventChecks {
    @Test static func requiredSymbolsUseTheFirstAvailableSpelling() throws {
        var lookups = [String]()
        let direct = try SkyLightSymbol.resolve { name in
            lookups.append(name)
            return name
        }
        #expect(direct.count == 22)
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
        for type: UInt32 in [0, 12345, .max] {
            #expect(DecodedSkyLightEvent.decode(type, data: nil, length: 0) == .ignored)
        }
    }
}
