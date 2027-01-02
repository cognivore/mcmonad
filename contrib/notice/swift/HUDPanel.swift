import AppKit

/// Intercept only events AppKit routed to this panel.
@MainActor
package protocol PanelInput: NSWindowDelegate {
    func consume(_ event: NSEvent) -> Bool
}

/// A borderless panel that becomes key so its embedded search field can
/// receive keystrokes. mcmonad-core runs as an `.accessory` app, so we
/// also `NSApp.activate` before showing it.
package final class KeyablePanel: NSPanel {
    package override var canBecomeKey: Bool { true }
    package override var canBecomeMain: Bool { false }

    package override func sendEvent(_ event: NSEvent) {
        if (delegate as? any PanelInput)?.consume(event) != true { super.sendEvent(event) }
    }
}

/// Cards stay above managed windows without taking keyboard focus.
@MainActor
package enum HUDPanel {
    package enum Interaction { case passive, buttons, keyboard }

    package enum Anchor: Sendable {
        case topRight(margin: CGFloat)
        case topCenter(topFraction: CGFloat)
    }

    package static func make(size: NSSize, cornerRadius: CGFloat, interaction: Interaction = .passive,
                             borderColor: NSColor? = nil) -> (panel: NSPanel, card: NSVisualEffectView) {
        let bounds = NSRect(origin: .zero, size: size)
        let panelType: NSPanel.Type = interaction == .keyboard ? KeyablePanel.self : NSPanel.self
        let panel = panelType.init(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .vibrantDark)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        switch interaction {
        case .passive:
            panel.ignoresMouseEvents = true
        case .buttons, .keyboard:
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = interaction == .buttons
        }

        // isFloatingPanel resets the level to 3, which the tiler can manage.
        panel.level = .popUpMenu

        let card = NSVisualEffectView(frame: bounds)
        card.material = .hudWindow
        card.blendingMode = .behindWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = cornerRadius
        card.layer?.masksToBounds = true
        card.autoresizingMask = [.width, .height]
        if let borderColor {
            card.layer?.borderWidth = 1
            card.layer?.borderColor = borderColor.cgColor
        }
        panel.contentView = card
        return (panel, card)
    }

    package static func stack(_ panels: [NSPanel], anchor: Anchor, gap: CGFloat = 0,
                              on screen: NSScreen? = NSScreen.main ?? NSScreen.screens.first) {
        guard let area = screen?.visibleFrame else { return }
        var topY: CGFloat = switch anchor {
        case .topRight(let margin): area.maxY - margin
        case .topCenter(let fraction): area.maxY - area.height * fraction
        }
        for panel in panels {
            let size = panel.frame.size
            let x: CGFloat = switch anchor {
            case .topRight(let margin): area.maxX - size.width - margin
            case .topCenter: area.midX - size.width / 2
            }
            topY -= size.height
            panel.setFrameOrigin(NSPoint(x: x, y: topY))
            topY -= gap
        }
    }
}
