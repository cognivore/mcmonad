import AppKit

/// Small cards in the corner of the main screen saying where a link opened.
/// They take no clicks and no focus, and go by themselves.
@MainActor
final class LinkNotice {
    private static let size = NSSize(width: 420, height: 44)
    private static let gap: CGFloat = 8
    private static let seconds: UInt64 = 6
    private static let most = 5
    private var cards: [NSPanel] = []

    func show(_ text: String) {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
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

        let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.size))
        card.material = .hudWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.layer?.masksToBounds = true
        panel.contentView = card
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.frame = NSRect(x: 14, y: 11, width: Self.size.width - 28, height: 20)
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
                x: area.maxX - Self.size.width - 16,
                y: area.maxY - 16 - CGFloat(i + 1) * Self.size.height - CGFloat(i) * Self.gap))
        }
    }
}
