import AppKit
import MCWindowModel
import os

private let logger = Logger(subsystem: "com.mcmonad.core", category: "DisplayManager")

@MainActor
final class DisplayManager {
    typealias RawScreen = (uuid: String, name: String, frame: CGRect, visible: CGRect)

    // Per-machine overrides keyed by persistent display UUID.
    private static let rolesKey = "screenRoles"

    var onScreensChanged: (@MainActor ([ScreenInfo]) -> Void)?

    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private let defaults: UserDefaults
    private let readScreens: @MainActor () -> [RawScreen]

    init(defaults: UserDefaults = .standard, screens: (@MainActor () -> [RawScreen])? = nil) {
        self.defaults = defaults
        self.readScreens = screens ?? {
            NSScreen.screens.map {
                (uuid: DisplayManager.uuid(of: $0), name: $0.localizedName,
                 frame: $0.frame, visible: $0.visibleFrame)
            }
        }
    }

    /// Attached displays in `NSScreen.screens` order (main first), with usable
    /// frames converted from AppKit bottom-left to top-left screen coordinates.
    func attachedDisplays() -> [AttachedDisplay] {
        let screens = readScreens()
        let primaryHeight = screens.first?.frame.height ?? 0
        return screens.enumerated().map { index, s in
            var frame = s.visible
            frame.origin.y = primaryHeight - s.visible.origin.y - s.visible.height
            return AttachedDisplay(uuid: s.uuid, name: s.name, frame: frame, isMain: index == 0)
        }
    }

    /// Compute roles from the very same reading as the reported geometry.
    func assignedDisplays() -> [(AttachedDisplay, ScreenRole)] {
        project { _, display, role in role.map { (display, $0) } }
    }

    func currentScreens() -> [ScreenInfo] {
        // Keep the native index even after all six roles are in use.
        project { index, display, role in
            ScreenInfo(screenId: index, frame: display.frame, uuid: display.uuid,
                       name: display.name, role: role ?? .auxTertiary)
        }
    }

    /// Remember a launcher role pick in `com.mcmonad.core` defaults
    /// (`screenRoles`) and tell the brain the updated screens.
    func assign(_ role: ScreenRole, to uuid: String) {
        let next = ScreenRoleMap.setting(role, for: uuid, in: explicitRoles)
        defaults.set(next.mapValues(\.rawValue), forKey: Self.rolesKey)
        let screens = currentScreens()
        logger.info("Screen role set: \(uuid, privacy: .private(mask: .hash)) → \(role.rawValue, privacy: .public)")
        onScreensChanged?(screens)
    }

    /// Report screens on display changes and Space transitions (leaving
    /// native fullscreen can unpark windows; the brain re-sends every frame).
    func startObserving() {
        stopObserving()
        report(NSApplication.didChangeScreenParametersNotification, from: .default,
               as: "Screen parameters changed")
        report(NSWorkspace.activeSpaceDidChangeNotification, from: NSWorkspace.shared.notificationCenter,
               as: "Active Space changed")
        logger.info("Display observer started")
    }

    func stopObserving() {
        for observer in observers { observer.center.removeObserver(observer.token) }
        observers = []
    }

    private var explicitRoles: [String: ScreenRole] {
        defaults.dictionary(forKey: Self.rolesKey)?.compactMapValues {
            ($0 as? String).flatMap(ScreenRole.init(rawValue:))
        } ?? [:]
    }

    private func project<T>(_ row: (Int, AttachedDisplay, ScreenRole?) -> T?) -> [T] {
        let displays = attachedDisplays()
        let assigned = ScreenRoleMap.assign(explicit: explicitRoles, displays: displays)
        return displays.enumerated().compactMap { index, display in row(index, display, assigned[display.uuid]) }
    }

    /// Stable panel UUID, unlike the display ID or screen index.
    private static func uuid(of screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let cfUUID = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return "screen-\(screen.localizedName)" }
        return CFUUIDCreateString(nil, cfUUID) as String
    }

    private func report(_ name: Notification.Name, from center: NotificationCenter, as what: String) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let screens = self.currentScreens()
                logger.info("\(what, privacy: .public): \(screens.count) screen(s)")
                self.onScreensChanged?(screens)
            }
        }
        observers.append((center, token))
    }
}
