import CoreGraphics
import Foundation
import os

/// The click listener disarms focusIntent before the next AX focus change.
/// Only the drag tap can consume a gesture. Both borrow their callback
/// context for the duration of the main run loop.
@MainActor
final class MouseTap {
    enum Input {
        case clicks(@MainActor () -> Void)
        case drag(MouseDragHandler)
    }

    private let input: Input
    private var port: CFMachPort?
    let options: CGEventTapOptions
    let mask: CGEventMask

    init(_ input: Input) {
        self.input = input
        let events: [CGEventType]
        switch input {
        case .clicks:
            options = .listenOnly
            events = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        case .drag:
            options = .defaultTap
            events = [.leftMouseDown, .leftMouseDragged, .leftMouseUp,
                      .rightMouseDown, .rightMouseDragged, .rightMouseUp]
        }
        mask = events.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
    }

    func withInstalled(_ run: () -> Void) {
        let name = options == .listenOnly ? "MouseDownMonitor" : "MouseDrag"
        let logger = Logger(subsystem: "com.mcmonad.core", category: name)
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: options,
            eventsOfInterest: mask, callback: mouseCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            logger.error("Could not install \(name, privacy: .public). Continuing without it. Check Accessibility and restart McMonad.")
            return run()
        }
        port = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logger.info("\(name, privacy: .public) started")
        defer {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            port = nil
            if case .drag(let handler) = input { handler.cancel() }
        }
        run()
    }

    func handle(_ type: CGEventType, at point: CGPoint, option: Bool) -> Bool {
        if type.disablesTap {
            if case .drag(let handler) = input { handler.cancel() }
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        switch input {
        case .clicks(let signal):
            DispatchQueue.main.async { signal() }
            return false
        case .drag(let handler):
            // A dispatch hop here would deliver the event before we can consume it.
            return handler.consume(type, at: point, option: option)
        }
    }
}

private extension CGEventType {
    var disablesTap: Bool { self == .tapDisabledByTimeout || self == .tapDisabledByUserInput }
}

private func mouseCallback(
    proxy _: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return .passUnretained(event) }
    let tap = Unmanaged<MouseTap>.fromOpaque(userInfo).takeUnretainedValue()
    let point = type.disablesTap ? .zero : event.location
    let option = !type.disablesTap && event.flags.contains(.maskAlternate)
    let consumed = MainActor.assumeIsolated { tap.handle(type, at: point, option: option) }
    // Core Graphics owns the incoming event and releases it after this callback.
    return consumed ? nil : .passUnretained(event)
}
