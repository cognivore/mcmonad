import AppKit
import MCWindowModel
@preconcurrency import ApplicationServices
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "AXFocusTracker")

/// One subscription per managed application. Only the server's main run
/// loop owns the observation and can deliver or retire it.
@MainActor
final class AXFocusTracker {
    private let pid: pid_t
    private var notify: ((UInt32) -> Void)?
    private var observer: AXObserver?

    init(pid: pid_t, notify: @escaping (WindowTarget) -> Void) {
        self.pid = pid
        self.notify = { id in
            if let target = WindowTarget(observed: (id, pid)) { notify(target) }
        }
    }

    func start() {
        guard observer == nil, notify != nil else { return }
        let status = AXObserverCreate(pid, { _, element, _, context in
            guard let context else { return }
            let owner = Unmanaged<AXFocusTracker>.fromOpaque(context).takeUnretainedValue()
            if let id = element.windowID() { owner.enqueue(id) }
        }, &observer)
        guard status == .success, let observer else {
            logger.error("Could not observe focus for pid \(self.pid), AX result \(status.rawValue). Activation events remain available.")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        let result = AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        if result == .success {
            // Releasing this AXObserver also removes its run-loop source.
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            logger.debug("Tracking AX focus for pid \(self.pid)")
        } else {
            logger.error("Focus notifications unavailable for pid \(self.pid), AX result \(result.rawValue). Activation events remain available.")
        }
        // A background app can remember focus without owning the keyboard.
        if let id = Self.initialFocus(pid, frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                                     read: { WindowFocus.focusedWindow(of: app)?.id }) {
            notify?(id)
        }
    }

    static func initialFocus(_ pid: pid_t, frontmost: () -> pid_t?, read: () -> UInt32?) -> UInt32? {
        guard frontmost() == pid, let id = read(), frontmost() == pid else { return nil }
        return id
    }

    func stop() {
        notify = nil
        observer = nil
    }

    @discardableResult
    nonisolated func enqueue(_ id: UInt32) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            self?.notify?(id)
        }
    }
}
