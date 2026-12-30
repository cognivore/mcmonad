import AppKit

/// Small cards in the corner of the main screen saying where a link opened,
/// or that an application has no new window to give,
/// as wide as what they say.
/// They take no clicks and no focus, and go by themselves.
@MainActor
package final class LinkNotice {
    package init() {}

    private static let height: CGFloat = 40
    private static let widest: CGFloat = 480
    private static let margin: CGFloat = 16
    private static let gap: CGFloat = 8
    private static let seconds: UInt64 = 6
    private static let most = 5
    private var cards: [NSPanel] = []

    package func show(_ text: String) {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        let fits = label.fittingSize
        let size = NSSize(width: min(ceil(fits.width) + 2 * Self.margin, Self.widest), height: Self.height)
        label.frame = NSRect(x: Self.margin, y: (size.height - fits.height) / 2,
                             width: size.width - 2 * Self.margin, height: fits.height)

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .vibrantDark)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        card.material = .hudWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.layer?.masksToBounds = true
        panel.contentView = card
        card.addSubview(label)

        while cards.count >= Self.most { cards.removeFirst().close() }
        cards.append(panel)
        arrange()
        panel.orderFrontRegardless()
        Task { [weak self, weak panel] in
            try? await Task.sleep(nanoseconds: Self.seconds * 1_000_000_000)
            guard let self, let panel else { return }
            panel.close()
            cards.removeAll { $0 === panel }
            arrange()
        }
    }

    private func arrange() {
        guard let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        for (i, card) in cards.enumerated() {
            card.setFrameOrigin(NSPoint(
                x: area.maxX - card.frame.width - 16,
                y: area.maxY - 16 - CGFloat(i + 1) * Self.height - CGFloat(i) * Self.gap))
        }
    }
}
