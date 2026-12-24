import AppKit
@preconcurrency import ApplicationServices

/// Opens another window of a running application by choosing the command for
/// it in the application's own menus.
///
/// The application is not brought to the front first: that would focus a
/// window it already has, and the view would follow to that window's
/// workspace. The new window comes back through SkyLight like any other and
/// the brain puts it on the workspace the user is on.
enum NewWindowOpener {
    enum Outcome: Equatable {
        case asked
        /// Its menus were read and none of their commands opens a window.
        case noCommand
        /// The same, but it has no window open either: opening the
        /// application again makes it show one.
        case noWindow
        /// Accessibility refused; the raw `AXError`.
        case failed(Int32)
    }

    /// The application's own menu and the one after it (File, Shell).
    private static let menus = 1...2
    private static let answerSeconds: Float = 2

    /// The process to ask: the one in front if it is this application, else
    /// the one started last. Nil when it is not running.
    @MainActor
    static func process(of app: AppIndex.AppEntry) -> pid_t? {
        let running = NSWorkspace.shared.runningApplications.filter {
            guard !$0.isTerminated else { return false }
            if let id = app.bundleId { return $0.bundleIdentifier == id }
            return $0.bundleURL?.resolvingSymlinksInPath() == app.url.resolvingSymlinksInPath()
        }
        let front = running.first { $0.isActive }
        return (front ?? running.max { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) })?
            .processIdentifier
    }

    /// Blocks while the application answers, so never on the main thread.
    static func open(pid: pid_t) -> Outcome {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, answerSeconds)
        var bar: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(application, kAXMenuBarAttribute as CFString, &bar)
        guard read == .success, let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            return .failed(read.rawValue)
        }
        var elements: [AXUIElement] = []
        var commands: [MenuCommand] = []
        for (i, menu) in children(unsafeDowncast(bar as AnyObject, to: AXUIElement.self)).enumerated()
        where menus.contains(i) {
            collect(menu, inside: [], into: &elements, &commands)
        }
        guard let chosen = newWindowCommand(among: commands) else {
            return (value(application, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == true ? .noWindow : .noCommand
        }
        let pressed = AXUIElementPerformAction(elements[chosen], kAXPressAction as CFString)
        // An application busy making the window may not answer in time.
        return pressed == .success || pressed == .cannotComplete ? .asked : .failed(pressed.rawValue)
    }

    /// The commands of a menu, and of its submenus named "New …".
    private static func collect(_ holder: AXUIElement, inside: [String],
                                into elements: inout [AXUIElement], _ commands: inout [MenuCommand]) {
        for item in children(holder).flatMap(children) {
            guard let title = value(item, kAXTitleAttribute) as? String, !title.isEmpty else { continue }
            if !children(item).isEmpty {
                if inside.isEmpty, title.lowercased().hasPrefix("new") {
                    collect(item, inside: [title], into: &elements, &commands)
                }
                continue
            }
            // Modifiers 0 is Command alone.
            let isCommandN = (value(item, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == "N"
                && (value(item, kAXMenuItemCmdModifiersAttribute) as? Int) == 0
            elements.append(item)
            commands.append(MenuCommand(inside: inside, title: title, isCommandN: isCommandN))
        }
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &out) == .success ? out : nil
    }
}
