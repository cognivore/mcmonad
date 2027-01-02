import AppKit
import MCWindowServer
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
        case malformedMenu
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
        let bar = application.read(kAXMenuBarAttribute)
        guard let element = bar.element else {
            return bar.status == .success ? .malformedMenu : .failed(bar.status.rawValue)
        }
        let items = element.read(kAXChildrenAttribute)
        guard let roots = items.children else {
            return items.status == .success ? .malformedMenu : .failed(items.status.rawValue)
        }
        var choice = NewWindowCommand<AXUIElement>()
        for (index, menu) in roots.enumerated() where menus.contains(index) {
            collect(menu.read(kAXChildrenAttribute).children ?? [], parent: nil, into: &choice)
        }
        guard let chosen = choice.selection else {
            return application.read(kAXWindowsAttribute).elements?.isEmpty == true ? .noWindow : .noCommand
        }
        let pressed = AXUIElementPerformAction(chosen, kAXPressAction as CFString)
        // An application busy making the window may not answer in time.
        return pressed == .success || pressed == .cannotComplete ? .asked : .failed(pressed.rawValue)
    }

    /// The commands of a menu, and of its submenus named "New …".
    private static func collect(_ menus: [AXUIElement], parent: String?,
                                into choice: inout NewWindowCommand<AXUIElement>) {
        for item in menus.flatMap({ $0.read(kAXChildrenAttribute).children ?? [] }) {
            guard let title = item.read(kAXTitleAttribute).string, !title.isEmpty,
                  let children = item.read(kAXChildrenAttribute).children else { continue }
            if children.isEmpty {
                // Modifiers zero means Command alone.
                choice.consider(item, title: title, parent: parent,
                    commandN: item.read(kAXMenuItemCmdCharAttribute).string?.uppercased() == "N"
                        && item.read(kAXMenuItemCmdModifiersAttribute).number == 0)
            } else if parent == nil, title.lowercased().hasPrefix("new") {
                collect(children, parent: title, into: &choice)
            }
        }
    }
}
