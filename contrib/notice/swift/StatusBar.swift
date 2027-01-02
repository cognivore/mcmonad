import AppKit

extension Timer {
    /// UI timers run on the main run loop. Stop when the controller goes away,
    /// even if its last window closed between two ticks.
    @MainActor
    package static func repeating<Owner: AnyObject & Sendable>(
        for owner: Owner, every seconds: TimeInterval = 1, _ tick: @escaping @MainActor (Owner) -> Void
    ) -> Timer {
        scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak owner] timer in
            guard let owner else { timer.invalidate(); return }
            MainActor.assumeIsolated { tick(owner) }
        }
    }
}

/// Owns a variable-length `NSStatusItem` paired with a delegate-driven `NSMenu`.
@MainActor
package final class StatusBarSlot {
    private var item: NSStatusItem?
    private let menu = NSMenu()

    package init(delegate: any NSMenuDelegate) {
        menu.delegate = delegate
        menu.autoenablesItems = false
    }

    package var button: NSStatusBarButton? { item?.button }

    @discardableResult
    package func show() -> NSStatusBarButton? {
        if item == nil {
            let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            created.menu = menu
            item = created
        }
        return item?.button
    }

    package func show(title: String, toolTip: String? = nil) {
        let button = show()
        button?.title = title
        button?.toolTip = toolTip
    }

    package func hide() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }
}

/// AppKit holds targets weakly. The row owns its action and the
/// action borrows the controller. A removed row or a different sender
/// cannot run the command, even if it has the same title or tag.
@MainActor
private final class MenuAction: NSObject {
    private weak var root: NSMenu?
    private weak var row: NSMenuItem?
    private let run: () -> Void

    init(_ row: NSMenuItem, run: @escaping () -> Void) {
        root = row.enabledRoot
        self.row = row
        self.run = run
    }

    @objc func selectRow(_ sender: Any?) {
        guard let row, let root, row.enabledRoot === root,
              sender as? NSMenuItem === row, row.action == #selector(selectRow(_:)),
              row.target === self, row.representedObject as? MenuAction === self else { return }
        run()
    }
}

@MainActor
extension NSMenuItem {
    fileprivate var enabledRoot: NSMenu? {
        guard isEnabled else { return nil }
        if let parent { return parent.enabledRoot }
        return menu
    }

    package func addSubmenu() -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false
        submenu = sub
        return sub
    }
}

@MainActor
extension NSMenu {
    @discardableResult
    package func addNote(_ title: String) -> NSMenuItem {
        let item = addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @discardableResult
    package func addAction<Owner: AnyObject>(_ title: String, for owner: Owner,
                                             checked: Bool = false, indentation: Int = 0,
                                             _ action: @escaping (Owner) -> Void) -> NSMenuItem {
        let item = addItem(withTitle: title, action: #selector(MenuAction.selectRow(_:)), keyEquivalent: "")
        let target = MenuAction(item) { [weak owner] in
            if let owner { action(owner) }
        }
        item.representedObject = target
        item.target = target
        if checked { item.state = .on }
        item.indentationLevel = indentation
        return item
    }

    package func addSubmenu(_ title: String) -> NSMenu {
        addItem(withTitle: title, action: nil, keyEquivalent: "").addSubmenu()
    }
}

/// Callers choose how much of a window title fits their row.
package func windowCaption<Title: StringProtocol>(app: String?, title: Title?) -> String {
    let name = app ?? "?"
    guard let title, !title.isEmpty else { return name }
    return "\(name) — \(title)"
}

/// Display labels use integral points. A wire coordinate outside the
/// platform integer range can still be displayed as unknown.
extension CGRect {
    private func pointLabel(_ value: CGFloat) -> String {
        Int(exactly: value.rounded(.towardZero))?.description ?? "?"
    }
    package var displaySizeLabel: String { "\(pointLabel(width))×\(pointLabel(height))" }
    package var displayFrameLabel: String {
        "[\(displaySizeLabel) @ (\(pointLabel(origin.x)),\(pointLabel(origin.y)))]"
    }
}
