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
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    var onDragCompleted: ((_ windowId: UInt32, _ pid: Int32, _ frame: CGRect) -> Void)?

    func start() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: mouseDragCallback,
            userInfo: selfPtr
        ) else {
            Self.logger.error("Failed to create CGEventTap for mouse drag")
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Self.logger.info("Mouse drag handler started")
    }

    func stop() {
        active = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    // The tap may have missed mouse-up while disabled.
    func resume() {
        active = nil
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }

    /// Return true only for events owned by this gesture. Option is
    /// sampled at mouse-down, so releasing it mid-drag is harmless.
    func consume(
        _ type: CGEventType, at point: CGPoint, option: Bool,
        hit: @MainActor (CGPoint) -> (WindowTarget, CGRect)? = MouseDragHandler.window,
        write: @MainActor (WindowTarget, CGRect, CGRect) -> Void = { target, frame, hint in
            AXWindowService.setFrame(frame, windowId: target.windowId, pid: target.pid, currentHint: hint)
        },
        read: @MainActor (WindowTarget) -> CGRect? = { AXWindowService.readFrame(windowId: $0.windowId, pid: $0.pid) }
    ) -> Bool {
        if type == .leftMouseDown || type == .rightMouseDown {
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
        case (.move, .leftMouseDragged), (.resize, .rightMouseDragged):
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

// This active tap runs synchronously on the main run loop. A dispatch
// hop would deliver the event to the application before we could consume it.
private func mouseDragCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return .passUnretained(event) }
    let handler = Unmanaged<MouseDragHandler>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { handler.resume() }
        return .passUnretained(event)
    }
    let point = event.location
    let option = event.flags.contains(.maskAlternate)
    let consumed = MainActor.assumeIsolated { handler.consume(type, at: point, option: option) }
    return consumed ? nil : .passUnretained(event)
}
