import AppKit
import MCWindowModel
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


/// kCPSUserGenerated mode flag
private let kCPSUserGenerated: UInt32 = 0x200

// MARK: - WindowFocus

package enum WindowFocus {
    /// The window macOS currently considers focused: the frontmost
    /// application's AX focused window, mapped back to a CGWindowID via
    /// _AXUIElementGetWindow. Returns nil when it can't be resolved (no
    /// frontmost app, no focused window, or the element has no window id).
    /// Shared by the "jump to active window" query and the window-search
    /// panel's Esc-restores-focus path.
    package static func frontmostFocusedWindow() -> WindowTarget? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let window = focusedWindow(of: AXUIElementCreateApplication(pid)) else { return nil }
        return WindowTarget(observed: (window.id, pid))
    }

    package static var showsFullscreen: Bool {
        SkyLight.shared.shownSpaces().contains(where: \.isFullscreen)
    }

    /// True only once the caller's target is the main window. Request a
    /// change only while the application still reports this target focused.
    package static func makeMain(_ target: WindowTarget) -> Bool {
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
        guard let element = app.read(attribute).element, let id = element.windowID() else { return nil }
        return (element, id)
    }

    @MainActor package static func focus(_ target: WindowTarget) {
        let windowId = target.windowId, pid = target.pid
        let tHash = TitleHash.hash(target)
        func record(_ source: FocusLog.Source, _ result: String, extra: String? = nil) {
            FocusLog.emit(source: source, windowId: windowId, pid: pid, tHash: tHash, result: result, extra: extra)
        }

        // Bringing its application to the front would not show a window on
        // another Space. It would only give the keyboard to something out
        // of sight, and stop 'SpaceReveal' from going there.
        let shown = SkyLight.shared.shownSpaces()
        guard spaceStep(shown: shown, target: SkyLight.shared.spaceInfos(of: windowId)) == .none else {
            record(.cmdFocusSLPS, "other-space", extra: "shown=\(shown.map(\.id))")
            return
        }

        // Step 1: Set front process with private API
        var psn = ProcessSerialNumber()
        let psnStatus = getProcessForPID(pid, &psn)
        guard psnStatus == noErr else {
            record(.cmdFocusSLPS, "getProcessForPID-failed", extra: "osStatus=\(psnStatus)")
            return
        }
        guard target.isCurrent() else { return record(.cmdFocusSLPS, "unconfirmed-owner") }
        let slpsStatus = _SLPSSetFrontProcessWithOptions(&psn, windowId, kCPSUserGenerated)
        record(.cmdFocusSLPS, slpsStatus == noErr ? "ok" : "err", extra: "osStatus=\(slpsStatus)")

        // Step 2: Post synthetic key-window events
        let posts = makeKeyWindow(windowId) { SLPSPostEventRecordTo(&psn, &$0) }
        record(.cmdFocusKey, posts == (noErr, noErr) ? "ok" : "err",
               extra: "firstOSStatus=\(posts.first) secondOSStatus=\(posts.second)")

        // Step 3: Raise the window via Accessibility
        record(.cmdFocusRaise, raiseWindow(target))

        // Step 4: activate last — this fires the OS activation notification that
        // external AX observers react to, so doing it last gives the app time to
        // update its own focus state first
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            record(.cmdFocusActivate, "already-frontmost")
        } else if let app = NSRunningApplication(processIdentifier: pid) {
            record(.cmdFocusActivate, app.activate() ? "ok" : "err")
        } else {
            record(.cmdFocusActivate, "no-running-app")
        }
    }

    // MARK: - AXRaise

    /// Both focus and workspace restoration log the outcome at their call site.
    static func raiseWindow(_ target: WindowTarget) -> String {
        raise(AXWindowService().lookup(windowId: target.windowId, pid: target.pid)) {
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

    static func makeKeyWindow(_ windowId: UInt32, post: (inout [UInt8]) -> OSStatus)
        -> (first: OSStatus, second: OSStatus) {
        var bytes = [UInt8](repeating: 0, count: 0xF8)
        bytes[0x04] = UInt8(bytes.count)
        for i in 0x20..<0x30 { bytes[i] = 0xFF }
        bytes[0x3A] = 0x10
        withUnsafeBytes(of: windowId) { bytes.replaceSubrange(0x3C..<0x40, with: $0) }

        bytes[0x08] = 0x01
        let first = post(&bytes)
        bytes[0x08] = 0x02
        return (first, post(&bytes))
    }
}
