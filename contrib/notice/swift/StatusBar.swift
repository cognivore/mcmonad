import AppKit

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

@MainActor
extension NSMenu {
    @discardableResult
    package func addNote(_ title: String) -> NSMenuItem {
        let item = addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @discardableResult
    package func addAction(_ title: String, target: AnyObject, action: Selector,
                           representedObject: Any? = nil, checked: Bool = false,
                           indentation: Int = 0) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = target
        item.representedObject = representedObject
        if checked { item.state = .on }
        if indentation != 0 { item.indentationLevel = indentation }
        return item
    }

    package func addSubmenu(_ title: String, target: AnyObject? = nil,
                            action: Selector? = nil, representedObject: Any? = nil) -> NSMenu {
        let item = addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = target
        item.representedObject = representedObject
        let sub = NSMenu()
        item.submenu = sub
        return sub
    }
}
