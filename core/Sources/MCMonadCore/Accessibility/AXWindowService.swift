import MCWindowModel
import AppKit
import ApplicationServices
import Foundation
import os

// MARK: - Private AX bridge

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ windowId: inout CGWindowID
) -> AXError

/// Private AX attribute set by VoiceOver and by some apps (Chrome/Chromium/
/// Electron/Firefox). While it is `true`, AX position/size writes are routed
/// through an animated path and land late or in the wrong place. Window
/// managers (yabai, Amethyst, AeroSpace) disable it around frame writes and
/// restore it afterwards — so do we.
/// `nonisolated(unsafe)`: an immutable CFString constant, like the framework's
/// own kAX* attributes (matches FrameLog's global-state pattern).
nonisolated(unsafe) private let kAXEnhancedUserInterface = "AXEnhancedUserInterface" as CFString

/// Whether a window is in native fullscreen. Undocumented, but the attribute
/// every application with fullscreen windows answers. `nonisolated(unsafe)`:
/// an immutable CFString constant, as above.
nonisolated(unsafe) private let kAXFullScreen = "AXFullScreen" as CFString

// MARK: - AXWindowService

/// AXUIElement wrapper for window metadata reads and frame writes.
/// All operations are static, safe: errors are logged, never crash.
package enum AXWindowService {
    private static let logger = Logger(
        subsystem: "com.mcmonad.core",
        category: "AXWindowService"
    )

    // MARK: - Window info

    /// Read metadata for a window identified by windowId + pid.
    /// Returns nil if the window or app is not accessible.
    static func info(windowId: UInt32, pid: pid_t) -> WindowInfo? {
        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            logger.debug("AX window not found: wid=\(windowId) pid=\(pid)")
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)

        // Batch-fetch window attributes
        let attributeNames: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXCloseButtonAttribute as CFString,
            kAXFullScreenButtonAttribute as CFString,
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString,
            kAXZoomButtonAttribute as CFString,
            kAXFullScreen,
        ]

        var valuesRef: CFArray?
        let batchResult = AXUIElementCopyMultipleAttributeValues(
            axWindow,
            attributeNames as CFArray,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesRef
        )

        guard batchResult == .success,
              let values = valuesRef as? [Any?],
              values.count >= 9
        else {
            logger.debug("Failed to batch-fetch AX attributes for wid=\(windowId)")
            return nil
        }

        func attr(_ index: Int) -> Any? {
            guard values.indices.contains(index) else { return nil }
            let v = values[index]
            if v is NSError { return nil }
            return v
        }

        func hasResolved(_ index: Int) -> Bool {
            attr(index) != nil
        }

        let role = attr(0) as? String
        let subrole = attr(1) as? String
        let title = attr(2) as? String

        // A window in native fullscreen can be made full screen and
        // resized, whatever its buttons say while it is: its zoom button is
        // not usable there.
        let inFullscreen = attr(8) as? Bool ?? false

        let hasCloseButton = hasResolved(3)
        // Some windows that don't really support fullscreen (System
        // Settings, Calculator) report the attribute as "resolved" by this
        // batch call — the underlying AX error comes back boxed as a value
        // rather than caught by the NSError filter above — so presence
        // alone isn't a reliable signal; the element itself has to check
        // out and be enabled too.
        let hasFullscreenButton = inFullscreen
            || (hasResolved(4) && buttonState(attr(4)) != .unusable)

        // Read frame
        let frame: CGRect
        if let posRaw = attr(5), let sizeRaw = attr(6),
           CFGetTypeID(posRaw as CFTypeRef) == AXValueGetTypeID(),
           CFGetTypeID(sizeRaw as CFTypeRef) == AXValueGetTypeID()
        {
            let posValue = unsafeDowncast(posRaw as AnyObject, to: AXValue.self)
            let sizeValue = unsafeDowncast(sizeRaw as AnyObject, to: AXValue.self)
            var pos = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posValue, .cgPoint, &pos),
               AXValueGetValue(sizeValue, .cgSize, &size)
            {
                frame = CGRect(origin: pos, size: size)
            } else {
                frame = .zero
            }
        } else {
            frame = .zero
        }

        // Determine if dialog
        let isDialog = subrole == "AXDialog"
            || (role == kAXWindowRole as String
                && subrole != kAXStandardWindowSubrole as String
                && !hasCloseButton)

        // Determine if fixed-size (no real zoom button). Same unreliable-
        // presence issue as kAXFullScreenButtonAttribute above, but for a
        // different app: Calculator's zoom button resolves in the batch
        // call while disabled, so presence alone isn't enough -- the
        // element has to be enabled too. (System Settings' zoom button, by
        // contrast, genuinely is enabled -- it really is resizable now, so
        // it won't be caught here; that's a real window, not a false
        // presence.) The subrole check this used to also require never
        // actually discriminated anything: every window here (fixed or
        // not) reports "AXStandardWindow".
        let hasZoomButton = hasResolved(7) && buttonState(attr(7)) != .unusable
        let isFixedSize = !hasZoomButton && !inFullscreen

        // App name and bundle ID
        var appName: String?
        var bundleId: String?

        var appTitleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            appElement,
            kAXTitleAttribute as CFString,
            &appTitleRef
        ) == .success {
            appName = appTitleRef as? String
        }

        if let runningApp = NSRunningApplication(processIdentifier: pid) {
            bundleId = runningApp.bundleIdentifier
            if appName == nil {
                appName = runningApp.localizedName
            }
        }

        return WindowInfo(
            windowId: windowId,
            pid: pid,
            title: title,
            appName: appName,
            bundleId: bundleId,
            subrole: subrole,
            isDialog: isDialog,
            isFixedSize: isFixedSize,
            hasCloseButton: hasCloseButton,
            hasFullscreenButton: hasFullscreenButton,
            frame: frame
        )
    }

    // MARK: - Native fullscreen

    /// Whether the window is in native fullscreen. macOS owns the frame of
    /// such a window: a position write is refused, and a size write can
    /// take hold inside the fullscreen Space. A window that does not
    /// answer is not taken to be.
    static func isFullscreen(_ axWindow: AXUIElement) -> Bool {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                  axWindow, kAXFullScreen, &valueRef
              ) == .success,
              let valueRef,
              CFGetTypeID(valueRef) == CFBooleanGetTypeID()
        else { return false }
        return CFBooleanGetValue((valueRef as! CFBoolean))
    }

    // MARK: - Set frame

    /// What became of a frame write.
    enum FrameWrite: String {
        case ok
        /// The application refused the position or the size.
        case err
        /// Not written: the window is in native fullscreen.
        case fullscreen
        /// Not written: the application does not list the window now (it
        /// is on another Space, or the application is not answering).
        case unresolved
        /// Not written: the frame is empty or not finite.
        case invalid
    }

    /// Write position and size to a window via AX, unless it is in native
    /// fullscreen.
    ///
    /// Write order follows OmniWM's heuristic:
    /// - If the window is **growing**, write position first then size
    ///   (avoids clipping against screen edge before the move).
    /// - If the window is **shrinking** (or unknown), write size first then position
    ///   (avoids temporary overlap before the shrink).
    ///
    /// The `currentHint` parameter is optional. When provided, it determines
    /// grow vs. shrink ordering. When nil, defaults to size-first (shrink order).
    @discardableResult
    static func setFrame(
        _ targetFrame: CGRect,
        windowId: UInt32,
        pid: pid_t,
        currentHint: CGRect? = nil
    ) -> FrameWrite {
        guard targetFrame.width > 0,
              targetFrame.height > 0,
              targetFrame.origin.x.isFinite,
              targetFrame.origin.y.isFinite,
              targetFrame.width.isFinite,
              targetFrame.height.isFinite
        else {
            logger.warning(
                "Invalid target frame for wid=\(windowId): \(String(describing: targetFrame))"
            )
            return .invalid
        }

        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            logger.debug("AX window not found for setFrame: wid=\(windowId) pid=\(pid)")
            return .unresolved
        }

        guard !isFullscreen(axWindow) else { return .fullscreen }

        var position = CGPoint(x: targetFrame.origin.x, y: targetFrame.origin.y)
        var size = CGSize(width: targetFrame.width, height: targetFrame.height)

        guard let positionValue = AXValueCreate(.cgPoint, &position),
              let sizeValue = AXValueCreate(.cgSize, &size)
        else {
            logger.error("AXValueCreate failed for wid=\(windowId)")
            return .err
        }

        // Disable AXEnhancedUserInterface on the app for the duration of the
        // geometry writes, then restore it (see the constant's note). The flag
        // lives on the *app* element, not the window — matching yabai's
        // AX_ENHANCED_UI_WORKAROUND. Without this, Chrome/Electron/Firefox (and
        // anything running while VoiceOver is on) animate or mis-place the move.
        let suppressed = suppressEnhancedUserInterface(pids: [pid])
        defer { restoreEnhancedUserInterface(suppressed) }

        let isGrowing: Bool
        if let hint = currentHint {
            isGrowing = targetFrame.width > hint.width + 0.5
                || targetFrame.height > hint.height + 0.5
        } else {
            isGrowing = false
        }

        let positionError: AXError
        let sizeError: AXError

        if isGrowing {
            positionError = AXUIElementSetAttributeValue(
                axWindow, kAXPositionAttribute as CFString, positionValue
            )
            sizeError = AXUIElementSetAttributeValue(
                axWindow, kAXSizeAttribute as CFString, sizeValue
            )
        } else {
            sizeError = AXUIElementSetAttributeValue(
                axWindow, kAXSizeAttribute as CFString, sizeValue
            )
            positionError = AXUIElementSetAttributeValue(
                axWindow, kAXPositionAttribute as CFString, positionValue
            )
        }

        if sizeError != .success {
            logger.debug("AX size write failed for wid=\(windowId): \(sizeError.rawValue)")
        }
        if positionError != .success {
            logger.debug("AX position write failed for wid=\(windowId): \(positionError.rawValue)")
        }

        return sizeError == .success && positionError == .success ? .ok : .err
    }

    // MARK: - Close window

    /// Press the close button on a window via AX.
    @discardableResult
    static func closeWindow(windowId: UInt32, pid: pid_t) -> Bool {
        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            logger.debug("AX window not found for close: wid=\(windowId) pid=\(pid)")
            return false
        }

        var closeButtonRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            axWindow,
            kAXCloseButtonAttribute as CFString,
            &closeButtonRef
        )

        guard result == .success, let closeButtonRef else {
            logger.debug("No close button for wid=\(windowId)")
            return false
        }

        guard CFGetTypeID(closeButtonRef) == AXUIElementGetTypeID() else {
            logger.debug("Close button is not an AXUIElement for wid=\(windowId)")
            return false
        }

        let buttonElement = unsafeDowncast(
            closeButtonRef as AnyObject,
            to: AXUIElement.self
        )
        let pressResult = AXUIElementPerformAction(
            buttonElement,
            kAXPressAction as CFString
        )

        if pressResult != .success {
            logger.debug(
                "AXPress on close button failed for wid=\(windowId): \(pressResult.rawValue)"
            )
            return false
        }

        return true
    }

    // MARK: - Minimize / Show

    /// Set the minimized state of a window via AX.
    @discardableResult
    static func setMinimized(windowId: UInt32, minimized: Bool) -> Bool {
        // We need the PID to find the window. Look it up via SkyLight.
        guard let snapshot = SkyLightQuery.queryWindow(windowId) else {
            logger.debug("Cannot find window \(windowId) for minimize toggle")
            return false
        }

        guard let axWindow = Self.findAXWindow(windowId: windowId, pid: snapshot.pid) else {
            logger.debug("AX window not found for minimize: wid=\(windowId)")
            return false
        }

        let result = AXUIElementSetAttributeValue(
            axWindow,
            kAXMinimizedAttribute as CFString,
            minimized as CFBoolean
        )

        if result != .success {
            logger.debug("AX minimize write failed for wid=\(windowId): \(result.rawValue)")
            return false
        }

        return true
    }

    // MARK: - Read frame only

    /// Read frame from AX for a given window.
    package static func readFrame(windowId: UInt32, pid: pid_t) -> CGRect? {
        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            return nil
        }

        let attributes = [
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString,
        ] as CFArray

        var valuesPtr: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            axWindow,
            attributes,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesPtr
        )

        guard result == .success,
              let values = valuesPtr as? [Any],
              values.count == 2
        else { return nil }

        let posRaw = values[0] as CFTypeRef
        let sizeRaw = values[1] as CFTypeRef

        guard CFGetTypeID(posRaw) == AXValueGetTypeID(),
              CFGetTypeID(sizeRaw) == AXValueGetTypeID()
        else { return nil }

        let posValue = unsafeDowncast(posRaw, to: AXValue.self)
        let sizeValue = unsafeDowncast(sizeRaw, to: AXValue.self)

        var pos = CGPoint.zero
        var size = CGSize.zero

        guard AXValueGetValue(posValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue, .cgSize, &size)
        else { return nil }

        return CGRect(origin: pos, size: size)
    }

    // MARK: - Internal: AXEnhancedUserInterface

    /// Whether the app currently has AXEnhancedUserInterface enabled.
    /// Absent or non-boolean ⇒ treated as off (matches yabai).
    private static func enhancedUserInterfaceEnabled(_ app: AXUIElement) -> Bool {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXEnhancedUserInterface, &valueRef) == .success,
              let valueRef,
              CFGetTypeID(valueRef) == CFBooleanGetTypeID()
        else { return false }
        return CFBooleanGetValue((valueRef as! CFBoolean))
    }

    /// What is known about a title-bar button the batch read resolved.
    private enum ButtonState {
        /// A real button that reports itself enabled.
        case enabled
        /// Not a button at all (the batch read boxes an AX error as a
        /// value for some windows), or a button that reports itself
        /// disabled. Either way the window lacks the capability.
        case unusable
        /// A real button whose enabled state could not be read: the
        /// application did not answer in time. Nothing is known.
        case unanswered
    }

    /// Classify a resolved title-bar button attribute. Only positive
    /// evidence makes a button `unusable`. An application that is slow to
    /// answer says nothing about its window, and reading that silence as
    /// "no fullscreen button" would float a window that should tile (the
    /// default manage hook floats windows without one).
    private static func buttonState(_ element: Any?) -> ButtonState {
        guard let element,
              CFGetTypeID(element as CFTypeRef) == AXUIElementGetTypeID()
        else { return .unusable }
        let axElement = unsafeDowncast(element as AnyObject, to: AXUIElement.self)
        var valueRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axElement, kAXEnabledAttribute as CFString, &valueRef)
        guard status == .success, let valueRef, CFGetTypeID(valueRef) == CFBooleanGetTypeID() else {
            return status == .cannotComplete ? .unanswered : .unusable
        }
        return CFBooleanGetValue((valueRef as! CFBoolean)) ? .enabled : .unusable
    }

    /// Clear AXEnhancedUserInterface on every app in `pids` where it is
    /// currently set, returning the app elements that were cleared so the
    /// caller can hand them to 'restoreEnhancedUserInterface' when its
    /// geometry writes are done. While the flag is set, Chrome/Electron/
    /// Gecko route AX geometry writes through an animated path: the write
    /// is acknowledged but applies late — or never, for a window whose
    /// compositing is throttled (fully occluded, e.g. parked in the hide
    /// corner). With the flag cleared, writes apply synchronously.
    static func suppressEnhancedUserInterface(
        pids: some Sequence<pid_t>
    ) -> [AXUIElement] {
        var suppressed: [AXUIElement] = []
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            if enhancedUserInterfaceEnabled(app) {
                AXUIElementSetAttributeValue(app, kAXEnhancedUserInterface, kCFBooleanFalse)
                suppressed.append(app)
            }
        }
        return suppressed
    }

    /// Re-set AXEnhancedUserInterface on app elements previously cleared by
    /// 'suppressEnhancedUserInterface'. Restoring matters: VoiceOver relies
    /// on the flag being left the way its owner set it.
    static func restoreEnhancedUserInterface(_ apps: [AXUIElement]) {
        for app in apps {
            AXUIElementSetAttributeValue(app, kAXEnhancedUserInterface, kCFBooleanTrue)
        }
    }

    // MARK: - Internal: find AX element for window

    static func findAXWindow(
        windowId: UInt32,
        pid: pid_t
    ) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)

        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsRef
        )

        guard result == .success,
              let windows = windowsRef as? [AXUIElement]
        else {
            return nil
        }

        for window in windows {
            var winId: CGWindowID = 0
            if _AXUIElementGetWindow(window, &winId) == .success,
               winId == windowId
            {
                return window
            }
        }

        return nil
    }
}
