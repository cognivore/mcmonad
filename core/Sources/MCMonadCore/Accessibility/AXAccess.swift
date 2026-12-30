import AppKit
@preconcurrency import ApplicationServices
import MCLog
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "Main")

@MainActor
enum AXAccess {
    /// A hung app must not hold the main thread for the default six seconds
    /// per call. The system-wide element sets the timeout for all AX elements.
    static func require() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        let options = ["AXTrustedCheckOptionPrompt" as CFString: true as CFBoolean] as CFDictionary
        guard !AXIsProcessTrustedWithOptions(options) else { return }

        // An accessory app cannot reliably raise a modal alert at launch.
        NSApplication.shared.setActivationPolicy(.regular)
        alert(
            title: "mcmonad cannot start: Accessibility not granted",
            body: """
            mcmonad-core needs Accessibility permission to enumerate \
            windows and move/focus them. Without it the window manager \
            cannot function — hotkeys would fire but nothing would move.

            Grant the permission in System Settings > Privacy & Security \
            > Accessibility (toggle 'mcmonad-core' to on). After granting, \
            launchd will respawn mcmonad-core automatically.
            """,
            dismiss: "Quit"
        )
        exit(78) // EX_CONFIG
    }

    /// The user requested a live diagnostic. The window manager keeps
    /// running even if no visible SkyLight window maps to an AX element.
    static func probe() {
        let snapshots = SkyLightQuery.queryAllVisibleWindows()

        guard !snapshots.isEmpty else {
            logger.fault(
                "AX<->SkyLight bridge probe found no visible top-level windows. Bridge cannot be exercised right now."
            )
            return
        }

        let ownPid = getpid()
        var bridged = 0
        var failureCounts: [String: Int] = [:]

        for snap in snapshots {
            if snap.pid == ownPid { continue }
            if AXWindowService.findAXWindow(
                windowId: snap.windowId,
                pid: snap.pid
            ) != nil {
                bridged += 1
                continue
            }
            failureCounts[classifyAXFailure(pid: snap.pid), default: 0] += 1
        }

        logger.info(
            "AX<->SkyLight bridge probe: \(bridged)/\(snapshots.count) windows bridged"
        )

        if bridged == 0 {
            let summary = failureCounts
                .map { "\($0.key)=\($0.value)" }
                .sorted()
                .joined(separator: ", ")
            alert(
                title: "AX <-> SkyLight bridge is broken",
                body: """
                mcmonad enumerated \(snapshots.count) visible windows via \
                SkyLight but could not map any of them back to an \
                AXUIElement. Without this mapping (private SPI \
                _AXUIElementGetWindow), mcmonad cannot resize, focus, or \
                close any window — every operation will silently no-op.

                Failure breakdown: \(summary)

                Most likely cause: Accessibility permission for mcmonad-core \
                was revoked or its code signature changed since being \
                granted. Re-grant it in System Settings > Privacy & \
                Security > Accessibility. If the problem persists after a \
                re-grant, this macOS version may have removed \
                _AXUIElementGetWindow and mcmonad needs to be updated.
                """
            )
        }
    }

    /// Inspect why findAXWindow failed for a given pid so the user gets
    /// an actionable failure breakdown rather than a count of nils.
    private static func classifyAXFailure(pid: pid_t) -> String {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsRef
        )
        switch result {
        case .success: return "no-matching-wid-in-ax-windows"
        case .cannotComplete: return "ax-cannot-complete"
        case .apiDisabled: return "ax-api-disabled"
        case .notImplemented: return "ax-not-implemented"
        case .invalidUIElement: return "ax-invalid-ui-element"
        default: return "ax-error-\(result.rawValue)"
        }
    }

    private static func alert(title: String, body: String, dismiss: String = "Dismiss") {
        let msg = "\(title)\n\(body)"
        logger.fault("\(msg, privacy: .public)")
        logStderr("mcmonad-core: \(msg)\n")

        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: dismiss)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn,
           let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
           ) {
            NSWorkspace.shared.open(url)
        }
    }
}
