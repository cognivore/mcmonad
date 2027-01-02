import MCWindowModel
import AppKit
import ApplicationServices
import Foundation
import os

// MARK: - Private AX bridge

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ windowId: inout CGWindowID
) -> AXError

/// Private AX attribute set by VoiceOver and by some apps (Chrome/Chromium/
/// Electron/Firefox). While it is `true`, AX position/size writes are routed
/// through an animated path and land late or in the wrong place. Window
/// managers (yabai, Amethyst, AeroSpace) disable it around frame writes and
/// restore it afterwards — so do we.
private let kAXEnhancedUserInterface = "AXEnhancedUserInterface"
private let kAXFullScreen = "AXFullScreen"

// AX returns CF objects. A failed operation may still have filled the out
// parameter. Keep its status but never use that value.
private func boxedValue(_ raw: Any?) -> AXValue? {
    guard let raw = raw as AnyObject?, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    return unsafeDowncast(raw, to: AXValue.self)
}

package struct AXAttribute {
    /// A failed copy takes precedence over any individual slot error.
    package let status: AXError
    fileprivate let value: CFTypeRef?

    init(_ raw: CFTypeRef?, status: AXError = .success) {
        // A successful batch may still carry an AX error in an individual slot.
        if status == .success, let box = boxedValue(raw), AXValueGetType(box) == .axError {
            var code = AXError.failure
            self.status = AXValueGetValue(box, .axError, &code) && code != .success ? code : .failure
            value = nil
        } else {
            self.status = status
            value = status == .success && !(raw is NSError) ? raw : nil
        }
    }

    package var string: String? { value as? String }

    package var number: NSNumber? { cfNumber(value) }

    /// The Swift array bridge alone can accept NSNull as an AXUIElement.
    /// Check the entire list before using even its first item.
    static func elements(in value: CFTypeRef?) -> LazyMapSequence<[AnyObject], AXUIElement>? {
        guard let list = value as? [AnyObject],
              list.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
        return list.lazy.map { unsafeDowncast($0, to: AXUIElement.self) }
    }

    package var elements: [AXUIElement]? { Self.elements(in: value).map(Array.init) }

    /// AX leaf items may omit the children attribute. An invalid
    /// value or a busy owner cannot establish that an item is a leaf.
    package var children: [AXUIElement]? {
        status == .attributeUnsupported || status == .noValue ? [] : elements
    }

    package var element: AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    /// Fullscreen and enhanced UI treat an absent or non-boolean flag as off.
    var isTrue: Bool {
        guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
    }

    /// Calculator has a disabled zoom button. A boxed AX error is not
    /// a button either. A *real* button whose owner times out is unknown:
    /// taking silence for "disabled" would float an ordinary slow window.
    func usableButton(read: (AXUIElement) -> AXAttribute = { $0.read(kAXEnabledAttribute) }) -> Bool {
        guard let element else { return false }
        let answer = read(element)
        return answer.status == .cannotComplete || answer.isTrue
    }
}

extension AXUIElement {
    package func read(_ name: String) -> AXAttribute {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, name as CFString, &value)
        return AXAttribute(value, status: status)
    }

    func windowID() -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(self, &id) == .success ? id : nil
    }
}

/// Pair each answer with the name used in this same request. The frame-only
/// path uses the same decoder without asking for the rest of the metadata.
struct AXBatch {
    private let answers: [String: AXAttribute]

    init?(names: [String], values: [AnyObject]) {
        guard names.count == values.count else { return nil }
        var attributes = [String: AXAttribute](minimumCapacity: names.count)
        for (name, value) in zip(names, values) {
            attributes[name] = AXAttribute(value)
        }
        answers = attributes
    }

    static func read(_ names: [String], from window: AXUIElement) -> AXBatch? {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, names as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject] else { return nil }
        return AXBatch(names: names, values: values)
    }

    subscript(name: String) -> AXAttribute {
        answers[name] ?? AXAttribute(nil, status: .noValue)
    }

    var frame: CGRect? {
        AXWindowService.decodeFrame(position: self[kAXPositionAttribute].value, size: self[kAXSizeAttribute].value)
    }
}

/// A single, pre-encoded write. Each selector travels with the matching
/// AXValue and the rectangle a frame trace should describe.
struct AXFrameAttribute {
    let name: String
    let value: AXValue
    let rect: CGRect
    let source: FrameLog.Source

    init?(_ write: FramePlan.Write, for target: CGRect) {
        switch write {
        case .position(var point):
            guard let position = AXValueCreate(.cgPoint, &point) else { return nil }
            name = kAXPositionAttribute
            value = position
            rect = CGRect(origin: point, size: target.size)
            source = .cmdAxPos
        case .size:
            var size = target.size
            guard let dimensions = AXValueCreate(.cgSize, &size) else { return nil }
            name = kAXSizeAttribute
            value = dimensions
            rect = target
            source = .cmdAxSize
        }
    }

    // Prepare everything before changing the app. A position-only move
    // must work even when the window refuses all size writes.
    static func movement(to frame: CGRect, resizeFrom previous: CGRect?) -> [Self]? {
        guard let position = Self(.position(frame.origin), for: frame) else { return nil }
        guard let previous else { return [position] }
        guard let size = Self(.size, for: frame) else { return nil }
        return FramePlan.grows(frame, from: previous) ? [position, size] : [size, position]
    }

    func apply(to window: AXUIElement) -> AXError {
        AXUIElementSetAttributeValue(window, name as CFString, value)
    }
}

// MARK: - AXWindowService

/// One synchronous read or placement batch. Never reuse a list across
/// commands or suspension points. A new operation needs fresh AX handles.
package final class AXWindowService {
    private static let logger = Logger(
        subsystem: "com.mcmonad.core",
        category: "AXWindowService"
    )

    // MARK: - Window info

    private static let geometry = [kAXPositionAttribute, kAXSizeAttribute]
    private static let metadata = geometry + [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXCloseButtonAttribute,
        kAXFullScreenButtonAttribute, kAXZoomButtonAttribute, kAXFullScreen,
    ]

    func read(_ names: [String], windowId: UInt32, pid: pid_t) -> AXBatch? {
        guard let window = try? lookup(windowId: windowId, pid: pid).get() else {
            Self.logger.debug("AX window not found: wid=\(windowId) pid=\(pid)")
            return nil
        }
        guard let batch = AXBatch.read(names, from: window) else {
            Self.logger.debug("Failed to batch-fetch AX attributes for wid=\(windowId)")
            return nil
        }
        return batch
    }

    func info(_ snapshot: WindowSnapshot) -> WindowInfo? {
        let pid = snapshot.pid
        guard let batch = read(Self.metadata, windowId: snapshot.windowId, pid: pid) else { return nil }
        let name = AXUIElementCreateApplication(pid).read(kAXTitleAttribute).string
        let app = NSRunningApplication(processIdentifier: pid)
        return Self.describe(batch, windowId: snapshot.windowId, pid: pid,
                        appName: name ?? app?.localizedName, bundleId: app?.bundleIdentifier)
    }

    static func describe(
        _ batch: AXBatch, windowId: UInt32, pid: pid_t, appName: String?, bundleId: String?,
        readEnabled: (AXUIElement) -> AXAttribute = { $0.read(kAXEnabledAttribute) }
    ) -> WindowInfo {
        let role = batch[kAXRoleAttribute].string
        let subrole = batch[kAXSubroleAttribute].string
        // Preserve the manage hook's presence test. Actually pressing the
        // button requires a freshly resolved AXUIElement in closeWindow.
        let hasClose = batch[kAXCloseButtonAttribute].element != nil
        let dialog = subrole == "AXDialog"
            || (role == kAXWindowRole && subrole != kAXStandardWindowSubrole && !hasClose)

        // Native fullscreen itself establishes both capabilities, even
        // while the zoom button is disabled. Geometry may arrive later.
        let full = batch[kAXFullScreen].isTrue
        let canEnter = full || batch[kAXFullScreenButtonAttribute].usableButton(read: readEnabled)
        let resizable = full || batch[kAXZoomButtonAttribute].usableButton(read: readEnabled)
        return WindowInfo(
            windowId: windowId, pid: pid, title: batch[kAXTitleAttribute].string,
            appName: appName, bundleId: bundleId, subrole: subrole,
            isDialog: dialog, isFixedSize: !resizable,
            hasCloseButton: hasClose, hasFullscreenButton: canEnter, frame: batch.frame ?? .zero
        )
    }

    // MARK: - Native fullscreen

    /// Whether the window is in native fullscreen. macOS owns the frame of
    /// such a window: a position write is refused, and a size write can
    /// take hold inside the fullscreen Space. A window that does not
    /// answer is not taken to be.
    static func isFullscreen(_ axWindow: AXUIElement) -> Bool {
        axWindow.read(kAXFullScreen).isTrue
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

    /// Move a window. Only a resize gesture also requests a size change.
    @discardableResult
    static func move(_ target: WindowTarget, to targetFrame: CGRect, resizeFrom previous: CGRect? = nil) -> FrameWrite {
        let windowId = target.windowId, pid = target.pid
        guard targetFrame.hasOrderedFiniteEdges, !targetFrame.isEmpty else {
            logger.warning(
                "Invalid target frame for wid=\(windowId): \(String(describing: targetFrame))"
            )
            return .invalid
        }

        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            logger.debug("AX window not found for move: wid=\(windowId) pid=\(pid)")
            return .unresolved
        }

        guard !isFullscreen(axWindow) else { return .fullscreen }

        guard let attributes = AXFrameAttribute.movement(to: targetFrame, resizeFrom: previous) else {
            logger.error("AXValueCreate failed for wid=\(windowId)")
            return .err
        }
        let suppressed = suppressEnhancedUserInterface(pids: [pid])
        defer { restoreEnhancedUserInterface(suppressed) }

        var outcome = FrameWrite.ok
        for attribute in attributes {
            let status = attribute.apply(to: axWindow)
            if status != .success {
                logger.debug("\(attribute.name) write failed for wid=\(windowId): \(status.rawValue)")
                outcome = .err
            }
        }
        return outcome
    }

    // MARK: - Close window

    /// Press the close button on a window via AX.
    @discardableResult
    static func closeWindow(windowId: UInt32, pid: pid_t) -> Bool {
        guard let axWindow = findAXWindow(windowId: windowId, pid: pid) else {
            logger.debug("AX window not found for close: wid=\(windowId) pid=\(pid)")
            return false
        }

        let button = axWindow.read(kAXCloseButtonAttribute)
        guard let element = button.element else {
            if button.value == nil {
                logger.debug("No close button for wid=\(windowId) status=\(button.status.rawValue)")
            } else {
                logger.debug("Close button is not an AXUIElement for wid=\(windowId)")
            }
            return false
        }
        let pressResult = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if pressResult != .success {
            logger.debug(
                "AXPress on close button failed for wid=\(windowId): \(pressResult.rawValue)"
            )
            return false
        }

        return true
    }

    // MARK: - Read frame only

    /// Read frame from AX for a given window.
    package static func readFrame(windowId: UInt32, pid: pid_t) -> CGRect? {
        AXWindowService().read(geometry, windowId: windowId, pid: pid)?.frame
    }

    static func decodeFrame(position: Any?, size: Any?) -> CGRect? {
        guard let posValue = boxedValue(position), let sizeValue = boxedValue(size) else { return nil }
        var pos = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue, .cgSize, &dimensions)
        else { return nil }

        let frame = CGRect(origin: pos, size: dimensions)
        return frame.hasOrderedFiniteEdges ? frame : nil
    }

    // MARK: - Internal: AXEnhancedUserInterface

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
            if app.read(kAXEnhancedUserInterface).isTrue {
                AXUIElementSetAttributeValue(app, kAXEnhancedUserInterface as CFString, kCFBooleanFalse)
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
            AXUIElementSetAttributeValue(app, kAXEnhancedUserInterface as CFString, kCFBooleanTrue)
        }
    }

    // MARK: - Internal: find AX element for window

    enum LookupFailure: Error, Equatable {
        case unavailable(AXError)
        case malformedList
        case noMatch(count: Int)
        case unreadableID(AXError, count: Int)
    }

    static func findAXWindow(windowId: UInt32, pid: pid_t) -> AXUIElement? {
        try? AXWindowService().lookup(windowId: windowId, pid: pid).get()
    }

    /// Read the owner's current list once. An unreadable sibling does not rule
    /// out a later match, but an incomplete search cannot establish absence.
    // Each synchronous operation owns one list per process. Stop at
    // the first match. Later lookups reuse the prefix before continuing.
    private struct List {
        var rest: LazyMapSequence<[AnyObject], AXUIElement>.Iterator?
        var known: [UInt32: AXUIElement] = [:]
        var missing: LookupFailure

        init(_ pid: pid_t, _ copy: (pid_t, inout CFTypeRef?) -> AXError) {
            var raw: CFTypeRef?
            let status = copy(pid, &raw)
            if status != .success {
                missing = .unavailable(status)
            } else if let windows = AXAttribute.elements(in: raw) {
                rest = windows.makeIterator()
                missing = .noMatch(count: windows.count)
            } else {
                missing = .malformedList
            }
        }

        mutating func find(_ wanted: UInt32, _ identify: (AXUIElement, inout CGWindowID) -> AXError)
            -> Result<AXUIElement, LookupFailure> {
            if let match = known[wanted] { return .success(match) }
            while let element = rest?.next() {
                var id: CGWindowID = 0
                let status = identify(element, &id)
                if status == .success {
                    if known[id] == nil { known[id] = element }
                    if id == wanted { return .success(element) }
                } else if case .noMatch(let total) = missing {
                    missing = .unreadableID(status, count: total)
                }
            }
            return .failure(missing)
        }
    }

    private var lists: [pid_t: List] = [:]

    func lookup(
        windowId: UInt32, pid: pid_t,
        copyWindows: (pid_t, inout CFTypeRef?) -> AXError = { pid, list in
            AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &list)
        },
        identifier: (AXUIElement, inout CGWindowID) -> AXError = _AXUIElementGetWindow
    ) -> Result<AXUIElement, LookupFailure> {
        lists[pid, default: List(pid, copyWindows)].find(windowId, identifier)
    }
}
