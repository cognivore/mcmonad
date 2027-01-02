import Carbon
import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

@MainActor
@Suite(.serialized) enum HotkeyChecks {
    private static func send(_ key: EventHotKeyID) throws -> OSStatus {
        var raw: EventRef?
        try #require(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                 0, 0, &raw) == noErr)
        let event = try #require(raw)
        defer { ReleaseEvent(event) }
        var copy = key
        try #require(SetEventParameter(event, UInt32(kEventParamDirectObject), UInt32(typeEventHotKeyID),
                                       MemoryLayout<EventHotKeyID>.size, &copy) == noErr)
        return SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    @Test static func retiredCommandCannotReachTheNextClient() async throws {
        let manager = HotkeyManager()
        var received: [Int] = []
        manager.register([])
        manager.unregisterAll()
        _ = try send(EventHotKeyID(signature: 0x4D43_4D4E, id: 8))
        manager.onHotkeyPressed = { received.append($0) }
        manager.register([])
        defer { manager.unregisterAll() }
        await withCheckedContinuation { next in
            DispatchQueue.main.async { next.resume() }
        }
        #expect(received.isEmpty)
    }
    @Test static func onlySuccessfulCurrentRegistrationsDispatch() throws {
        let json = #"[{"id":0,"keyCode":6,"modifiers":0},{"id":4294967295,"keyCode":7,"modifiers":1},{"id":7,"keyCode":8,"modifiers":2}]"#
        let specs = try JSONDecoder().decode([HotkeySpec].self, from: Data(json.utf8))
        let manager = HotkeyManager()
        defer { manager.unregisterAll() }
        var keys: [EventHotKeyID] = []
        var received: [Int] = []
        var released: [UInt32] = []
        manager.onHotkeyPressed = { received.append($0) }
        func claim(_ spec: HotkeySpec, _ key: EventHotKeyID) -> HotkeyManager.Binding {
            keys.append(key)
            guard spec.id != 7 else { return .failed(OSStatus(eventHotKeyExistsErr)) }
            return .acquired {
                released.append(spec.id)
                return spec.id == 0 ? OSStatus(eventHotKeyInvalidErr) : noErr
            }
        }
        // Only the handler runs in the test process. No system shortcuts are claimed.
        manager.register(specs, bind: claim)
        try #require(keys.count == 3)
        _ = try send(EventHotKeyID(signature: 1, id: keys[0].id))
        _ = try send(keys[2])
        #expect(received.isEmpty)
        #expect(try send(keys[0]) == noErr)
        #expect(try send(keys[1]) == noErr)
        #expect(received == [0, Int(UInt32.max)])
        manager.register([specs[0]], bind: claim)
        try #require(keys.count == 4)
        #expect(released.sorted() == [0, UInt32.max])
        #expect(Set(keys.map(\.id)).count == keys.count)
        for key in keys.prefix(3) { _ = try send(key) }
        #expect(received == [0, Int(UInt32.max)])
        #expect(try send(keys[3]) == noErr)
        manager.unregisterAll()
        _ = try send(keys[3])
        #expect(received == [0, Int(UInt32.max), 0])
        #expect(released.sorted() == [0, 0, UInt32.max])
    }
    @Test static func removingTheHandlerReleasesTheCallbackOwner() throws {
        let spec = try JSONDecoder().decode(HotkeySpec.self, from: Data(#"{"id":91,"keyCode":6,"modifiers":0}"#.utf8))
        weak var owner: HotkeyManager?
        var releases = 0
        do {
            let manager = HotkeyManager()
            owner = manager
            for _ in 1...8 {
                manager.register([spec]) { _, _ in .acquired { releases += 1; return noErr } }
            }
            manager.unregisterAll()
            manager.unregisterAll()
        }
        #expect(releases == 8)
        #expect(owner == nil)
    }
}
