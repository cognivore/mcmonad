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

        let (panel, card) = HUDPanel.make(size: size, cornerRadius: 12)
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
        HUDPanel.stack(cards, anchor: .topRight(margin: Self.margin), gap: Self.gap)
    }
}
