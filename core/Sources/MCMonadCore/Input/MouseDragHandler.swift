import AppKit
import CoreGraphics
import MCWindowModel
import os

/// Option-left moves a window. Option-right grabs the nearest corner.
/// Every displacement is relative to mouse-down, even if AX clamped a write.
@MainActor
final class MouseDragHandler {
    private static let logger = Logger(subsystem: "com.mcmonad.core", category: "MouseDrag")

    private struct Drag {
        enum Action {
            case move
            case resize(left: Bool, top: Bool)
        }

        let target: WindowTarget
        let start: CGPoint
        let initial: CGRect
        let action: Action

        func frame(at point: CGPoint) -> CGRect {
            let dx = point.x - start.x
            let dy = point.y - start.y
            switch action {
            case .move:
                return initial.offsetBy(dx: dx, dy: dy)
            case .resize(let left, let top):
                // Only size is clamped. The grabbed origin follows the
                // pointer even after reaching the 100-point minimum.
                return CGRect(
                    x: initial.origin.x + (left ? dx : 0),
                    y: initial.origin.y + (top ? dy : 0),
                    width: max(100, initial.width + (left ? -dx : dx)),
                    height: max(100, initial.height + (top ? -dy : dy))
                )
            }
        }
    }

    private var active: Drag?
    var onDragCompleted: ((_ windowId: UInt32, _ pid: Int32, _ frame: CGRect) -> Void)?

    func cancel() { active = nil }

    func retired(_ id: UInt32, pid: pid_t) {
        if active?.target.windowId == id, active?.target.pid == pid { cancel() }
    }

    /// Return true only for events owned by this gesture. Option is
    /// sampled at mouse-down, so releasing it mid-drag is harmless.
    func consume(
        _ type: CGEventType, at point: CGPoint, option: Bool,
        hit: @MainActor (CGPoint) -> (WindowTarget, CGRect)? = MouseDragHandler.window,
        write: @MainActor (WindowTarget, CGRect, CGRect?) -> Void = { target, frame, previous in
            AXWindowService.move(target, to: frame, resizeFrom: previous)
        },
        read: @MainActor (WindowTarget) -> CGRect? = { AXWindowService.readFrame(windowId: $0.windowId, pid: $0.pid) }
    ) -> Bool {
        if type == .leftMouseDown || type == .rightMouseDown {
            // A second press of the same button ends the old drag
            // even if its release was missed during a tap interruption.
            switch (active?.action, type) {
            case (.move, .leftMouseDown), (.resize, .rightMouseDown): cancel()
            default: break
            }
            guard option, let (target, bounds) = hit(point) else { return false }
            let frame = read(target) ?? bounds
            let action: Drag.Action = type == .leftMouseDown
                ? .move : .resize(left: point.x < frame.midX, top: point.y < frame.midY)
            active = Drag(target: target, start: point, initial: frame, action: action)
            Self.logger.debug("Start \(String(describing: action)): wid=\(target.windowId) at \(point.x),\(point.y)")
            return true
        }

        guard let drag = active else { return false }
        let target = drag.target
        switch (drag.action, type) {
        case (.move, .leftMouseDragged):
            write(target, drag.frame(at: point), nil)
        case (.resize, .rightMouseDragged):
            write(target, drag.frame(at: point), drag.initial)
        case (.move, .leftMouseUp), (.resize, .rightMouseUp):
            active = nil
            // Window constraints can change the requested frame. Only
            // publish the final frame AX observed for this exact owner.
            if let frame = read(target) {
                Self.logger.debug(
                    "Drag completed: wid=\(target.windowId) final=\(frame.origin.x),\(frame.origin.y) \(frame.width)x\(frame.height)"
                )
                onDragCompleted?(target.windowId, target.pid, frame)
            }
        default:
            return false
        }
        return true
    }

    private static func window(at point: CGPoint) -> (WindowTarget, CGRect)? {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        return hit(at: point, in: windows, excluding: getpid())
    }

    static func hit(at point: CGPoint, in windows: [[String: Any]], excluding myPid: pid_t) -> (WindowTarget, CGRect)? {
        for info in windows {
            guard info[kCGWindowLayer as String] as? Int == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != myPid,
                  let id = info[kCGWindowNumber as String] as? UInt32,
                  let target = WindowTarget(observed: (id, pid)),
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point)
            else { continue }

            return (target, frame)
        }
        return nil
    }
}
