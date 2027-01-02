import Carbon
import MCLog
import MCWindowModel

private let signature: UInt32 = 0x4D43_4D4E  // MCMN

/// A wire id names a command in one brain. A Carbon id names one
/// registration, even if a replacement brain reuses the same command id.
@MainActor
final class HotkeyManager {
    private static var next: UInt32 = 0
    private var active: [UInt32: (command: UInt32, release: () -> OSStatus)] = [:]
    private var handler: EventHandlerRef?
    var onHotkeyPressed: (@MainActor (Int) -> Void)?

    enum Binding {
        case acquired(release: () -> OSStatus)
        case failed(OSStatus)
    }

    private static func acquire(_ spec: HotkeySpec, _ key: EventHotKeyID) -> Binding {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, key, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return .failed(status) }
        return .acquired { UnregisterEventHotKey(ref) }
    }

    func register(_ hotkeys: [HotkeySpec], bind: @MainActor (HotkeySpec, EventHotKeyID) -> Binding = HotkeyManager.acquire) {
        unregisterAll()
        guard !hotkeys.isEmpty else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let owner = Unmanaged.passRetained(self)
        let status = InstallEventHandler(GetApplicationEventTarget(), pressed, 1, &type, owner.toOpaque(), &handler)
        guard status == noErr, handler != nil else {
            owner.release()
            logStderr("Hotkeys unavailable. Carbon handler installation failed with status \(status). Reload to retry.\n")
            return
        }
        logStderr("HotkeyManager: registering \(hotkeys.count) hotkeys\n")
        for spec in hotkeys {
            guard Self.next < .max else {
                logStderr("No unique Carbon hotkey ids left. Restart the window server to bind the remaining keys.\n")
                return
            }
            Self.next += 1
            let key = EventHotKeyID(signature: signature, id: Self.next)
            let label = "hotkey id=\(spec.id) keyCode=\(spec.keyCode) modifiers=\(spec.modifiers)"
            switch bind(spec, key) {
            case .acquired(let release):
                active[key.id] = (spec.id, release)
                logStderr("  OK \(label)\n")
            case .failed(let status):
                logStderr("  FAIL \(label) status=\(status). This shortcut is inactive. Check for conflicts and reload.\n")
            }
        }
    }

    func unregisterAll() {
        let retired = active
        active.removeAll()
        for binding in retired.values {
            let status = binding.release()
            if status != noErr {
                logStderr("Carbon could not release hotkey \(binding.command) (status \(status)). The shortcut is disabled here. Restart the window server to release it.\n")
            }
        }
        guard let old = handler else { return }
        handler = nil
        let status = RemoveEventHandler(old)
        if status == noErr {
            Unmanaged.passUnretained(self).release()
        } else {
            // Keep the callback context alive if Carbon cannot confirm removal.
            logStderr("Carbon handler removal failed (status \(status)). Old hotkeys are inactive. Restart the window server.\n")
        }
    }

    func dispatch(_ key: EventHotKeyID) -> OSStatus {
        guard key.signature == signature, let binding = active[key.id] else { return OSStatus(eventNotHandledErr) }
        logStderr("HotkeyManager: pressed id=\(binding.command)\n")
        onHotkeyPressed?(Int(binding.command))
        return noErr
    }
}

private func pressed(_: EventHandlerCallRef?, event: EventRef?, context: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let context else { return OSStatus(eventNotHandledErr) }
    var key = EventHotKeyID()
    let status = GetEventParameter(event, UInt32(kEventParamDirectObject), UInt32(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
    guard status == noErr else { return OSStatus(eventNotHandledErr) }
    let owner = Unmanaged<HotkeyManager>.fromOpaque(context).takeUnretainedValue()
    return MainActor.assumeIsolated { owner.dispatch(key) }
}
