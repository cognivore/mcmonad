import AppKit
import ApplicationServices
import Foundation
import os

// Private API declarations via @_silgen_name (same approach as OmniWM)
@_silgen_name("GetProcessForPID")
private func getProcessForPID(_ pid: pid_t, _ psn: inout ProcessSerialNumber) -> OSStatus

@_silgen_name("_SLPSSetFrontProcessWithOptions")
private func _SLPSSetFrontProcessWithOptions(
    _ psn: inout ProcessSerialNumber,
    _ wid: UInt32,
    _ mode: UInt32
) -> OSStatus

@_silgen_name("SLPSPostEventRecordTo")
private func SLPSPostEventRecordTo(
    _ psn: inout ProcessSerialNumber,
    _ bytes: UnsafeMutablePointer<UInt8>
) -> OSStatus

// _AXUIElementGetWindow is declared in AXWindowService.swift

/// kCPSUserGenerated mode flag
private let kCPSUserGenerated: UInt32 = 0x200

// MARK: - WindowFocus

package enum WindowFocus {
    package static func focus(windowId: UInt32, pid: pid_t) {
        focusWindow(pid: pid, windowId: windowId)
    }

    /// The window macOS currently considers focused: the frontmost
    /// application's AX focused window, mapped back to a CGWindowID via
    /// _AXUIElementGetWindow. Returns nil when it can't be resolved (no
    /// frontmost app, no focused window, or the element has no window id).
    /// Shared by the "jump to active window" query and the window-search
    /// panel's Esc-restores-focus path.
    package static func frontmostFocusedWindow() -> (windowId: UInt32, pid: pid_t)? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let window = focusedWindow(of: AXUIElementCreateApplication(pid)) else { return nil }
        return (window.id, pid)
    }

    package static var showsFullscreen: Bool {
        SkyLight.shared.shownSpaces().contains(where: \.isFullscreen)
    }

    /// True only once the caller's target is the main window. Request a
    /// change only while the application still reports this target focused.
    package static func makeMain(_ target: (windowId: UInt32, pid: pid_t)) -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        if window(of: app, attribute: kAXMainWindowAttribute)?.id == target.windowId { return true }
        if let focused = focusedWindow(of: app), focused.id == target.windowId {
            AXUIElementSetAttributeValue(focused.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        return false
    }

    static func focusedWindow(of app: AXUIElement) -> (element: AXUIElement, id: CGWindowID)? {
        window(of: app, attribute: kAXFocusedWindowAttribute)
    }

    private static func window(of app: AXUIElement, attribute: String) -> (element: AXUIElement, id: CGWindowID)? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeDowncast(value as AnyObject, to: AXUIElement.self)
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success else { return nil }
        return (element, id)
    }

    package static func focusWindow(pid: pid_t, windowId: UInt32) {
        let tHash = TitleHash.hash(windowId: windowId, pid: pid)

        // Bringing its application to the front would not show a window on
        // another Space. It would only give the keyboard to something out
        // of sight, and stop 'SpaceReveal' from going there.
        let shown = SkyLight.shared.shownSpaces()
        guard spaceStep(shown: shown, target: SkyLight.shared.spaceInfos(of: windowId)) == .none else {
            FocusLog.emit(source: .cmdFocusSLPS, windowId: windowId, pid: pid,
                          tHash: tHash, result: "other-space", extra: "shown=\(shown.map(\.id))")
            return
        }

        // Step 1: Set front process with private API
        var psn = ProcessSerialNumber()
        let psnStatus = getProcessForPID(pid, &psn)
        guard psnStatus == noErr else {
            FocusLog.emit(source: .cmdFocusSLPS, windowId: windowId, pid: pid,
                          tHash: tHash,
                          result: "getProcessForPID-failed", extra: "osStatus=\(psnStatus)")
            return
        }
        let slpsStatus = _SLPSSetFrontProcessWithOptions(&psn, windowId, kCPSUserGenerated)
        FocusLog.emit(source: .cmdFocusSLPS, windowId: windowId, pid: pid,
                      tHash: tHash,
                      result: slpsStatus == noErr ? "ok" : "err",
                      extra: "osStatus=\(slpsStatus)")

        // Step 2: Post synthetic key-window events
        makeKeyWindow(psn: &psn, windowId: windowId)
        FocusLog.emit(source: .cmdFocusKey, windowId: windowId, pid: pid,
                      tHash: tHash, result: "ok")

        // Step 3: Raise the window via Accessibility
        let raiseResult = raiseWindow(pid: pid, windowId: windowId)
        FocusLog.emit(source: .cmdFocusRaise, windowId: windowId, pid: pid,
                      tHash: tHash, result: raiseResult)

        // Step 4: activate last — this fires the OS activation notification that
        // external AX observers react to, so doing it last gives the app time to
        // update its own focus state first
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "already-frontmost")
        } else if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "ok")
        } else {
            FocusLog.emit(source: .cmdFocusActivate, windowId: windowId, pid: pid,
                          tHash: tHash, result: "no-running-app")
        }
    }

    // MARK: - AXRaise

    /// Both focus and workspace restoration log the outcome at their call site.
    static func raiseWindow(pid: pid_t, windowId: UInt32) -> String {
        raise(AXWindowService.lookup(windowId: windowId, pid: pid)) {
            AXUIElementPerformAction($0, kAXRaiseAction as CFString)
        }
    }

    static func raise(
        _ lookup: Result<AXUIElement, AXWindowService.LookupFailure>,
        perform: (AXUIElement) -> AXError
    ) -> String {
        switch lookup {
        case .failure(.noMatch(let count)): return "wid-not-found-among-\(count)"
        case .failure(.unreadableID(let error, let count)): return "ax-window-id-error(\(error.rawValue))-among-\(count)"
        case .failure(.unavailable), .failure(.malformedList): return "ax-windows-failed"
        case .success(let window):
            let status = perform(window)
            return status == .success ? "ok" : "ax-raise-error(\(status.rawValue))"
        }
    }

    // MARK: - Synthetic key-window events

    private static func makeKeyWindow(
        psn: inout ProcessSerialNumber,
        windowId: UInt32
    ) {
        var eventBytes = [UInt8](repeating: 0, count: 0xF8)

        eventBytes[0x04] = 0xF8

        for i in 0x20 ..< 0x30 {
            eventBytes[i] = 0xFF
        }

        eventBytes[0x3A] = 0x10

        withUnsafeBytes(of: windowId) { ptr in
            eventBytes[0x3C] = ptr[0]
            eventBytes[0x3D] = ptr[1]
            eventBytes[0x3E] = ptr[2]
            eventBytes[0x3F] = ptr[3]
        }

        eventBytes[0x08] = 0x01
        _ = SLPSPostEventRecordTo(&psn, &eventBytes)

        eventBytes[0x08] = 0x02
        _ = SLPSPostEventRecordTo(&psn, &eventBytes)
    }
}
