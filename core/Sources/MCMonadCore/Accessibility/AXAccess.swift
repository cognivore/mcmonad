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
            switch AXWindowService.lookup(windowId: snap.windowId, pid: snap.pid) {
            case .success: bridged += 1
            case .failure(let error): failureCounts[classifyAXFailure(error), default: 0] += 1
            }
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
                title: "mcmonad could not match any windows in Accessibility",
                body: """
                SkyLight listed \(snapshots.count) visible windows. Accessibility \
                did not confirm a match for any of the windows checked. \
                mcmonad cannot move, focus or close a window until it can \
                match that window to its application.

                Run the check again with an application window open and \
                responsive. If it still fails, check the Accessibility grant \
                for mcmonad-core in System Settings. If it is enabled, \
                report the failure breakdown below.

                Failure breakdown: \(summary)
                """
            )
        }
    }

    static func classifyAXFailure(_ failure: AXWindowService.LookupFailure) -> String {
        switch failure {
        case .noMatch: return "no-matching-wid-in-ax-windows"
        case .malformedList: return "ax-invalid-window-list"
        case .unreadableID(let error, _): return "ax-window-id-error(\(error.rawValue))"
        case .unavailable(.cannotComplete): return "ax-cannot-complete"
        case .unavailable(.apiDisabled): return "ax-api-disabled"
        case .unavailable(.notImplemented): return "ax-not-implemented"
        case .unavailable(.invalidUIElement): return "ax-invalid-ui-element"
        case .unavailable(let error): return "ax-error-\(error.rawValue)"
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
