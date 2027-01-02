import MCWindowModel
import AppKit

/// One render record per window: the snapshot entry plus the
/// SkyLight-observed actual frame at apply-time. Cached so the
/// AppKit draw cycle (which can fire at arbitrary times) does not
/// re-query macOS for every redraw.
struct OverlayRenderEntry: Sendable {
    let entry: OverlayWindowEntry
    let actualFrame: CGRect?
}

/// One full-screen overlay view, drawn per visible workspace. Flipped
/// so coordinates match the wire format (top-left origin).
@MainActor
final class OverlayView: NSView {
    /// The wire-format frame of the workspace this overlay covers, in
    /// global top-left coords. Used to translate per-window snapshot
    /// frames into view-local coords.
    var workspaceFrame: CGRect = .zero
    var workspaceTag: String = ""
    var renderEntries: [OverlayRenderEntry] = []

    override var isFlipped: Bool { true }

    /// AppKit/CoreAnimation tries to keep our view "valid" while the
    /// window is hidden; this can cause the menu bar to draw under a
    /// transparent layer. Returning true tells AppKit to skip
    /// composition tricks and treat us as a pure overlay.
    override var wantsDefaultClipping: Bool { false }

    func apply(workspaceFrame: CGRect, workspaceTag: String, entries: [OverlayRenderEntry]) {
        self.workspaceFrame = workspaceFrame
        self.workspaceTag = workspaceTag
        self.renderEntries = entries
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Workspace pill in top-left of the screen
        drawBadge(
            "mcmonad · ws \"\(workspaceTag)\"", at: CGPoint(x: 12, y: 12),
            font: .monospacedSystemFont(ofSize: 11, weight: .semibold),
            pad: 6, radius: 4,
            fill: NSColor.black.withAlphaComponent(0.75),
            stroke: NSColor.systemPurple.withAlphaComponent(0.9)
        )

        for re in renderEntries {
            drawWindow(re, ctx: ctx)
        }
    }

    // MARK: - Per-window border + label

    private func drawWindow(_ re: OverlayRenderEntry, ctx: CGContext) {
        let entry = re.entry
        let intended = entry.frame
        let actual = re.actualFrame ?? intended

        // Border around ACTUAL (where the window really is right now).
        // The "delta" between intended and actual is what we color-code.
        let local = actual.offsetBy(dx: -workspaceFrame.origin.x, dy: -workspaceFrame.origin.y)
        let delta = FrameAssignment.Delta(from: intended, to: actual)

        let borderColor, labelColor: NSColor
        if delta.matches {
            borderColor = entry.isFloating ? .systemCyan.withAlphaComponent(0.9) : .systemGreen.withAlphaComponent(0.85)
            labelColor = entry.isFocused ? .systemBlue.withAlphaComponent(0.8) : .black.withAlphaComponent(0.75)
        } else {
            borderColor = .systemRed.withAlphaComponent(0.9)
            labelColor = .systemRed.withAlphaComponent(0.85)
        }
        let strokeWidth: CGFloat = entry.isFocused ? 4 : 2

        ctx.saveGState()
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(strokeWidth)
        let inset = strokeWidth / 2
        ctx.stroke(local.insetBy(dx: inset, dy: inset))
        ctx.restoreGState()

        var lines: [String] = []
        let wsTag = entry.workspaceTag.map { "ws=\"\($0)\" " } ?? ""
        lines.append("\(wsTag)wid=\(entry.windowId) pid=\(entry.pid)")
        let app = entry.appName ?? "?"
        let title = entry.title.map { String($0.prefix(72)) } ?? ""
        lines.append(title.isEmpty ? app : "\(app) — \(title)")
        if entry.isFloating {
            lines.append("FLOATING")
        }
        if !delta.matches {
            lines.append("want=\(intended.compactDescription)")
            lines.append("got=\(actual.compactDescription) DEFIED Δ=\(delta.compactDescription)")
        }

        let labelOffset = strokeWidth + 2
        drawBadge(
            lines.joined(separator: "\n"),
            at: CGPoint(x: local.origin.x + labelOffset, y: local.origin.y + labelOffset),
            font: .monospacedSystemFont(ofSize: 10, weight: .regular),
            pad: 4, radius: 3, fill: labelColor
        )
    }

    private func drawBadge(
        _ text: String, at origin: CGPoint, font: NSFont,
        pad: CGFloat, radius: CGFloat, fill: NSColor,
        stroke: NSColor? = nil
    ) {
        let str = NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: NSColor.white]
        )
        let size = str.boundingRect(
            with: NSSize(width: 9999, height: 9999),
            options: [.usesLineFragmentOrigin]
        ).size
        let box = NSRect(
            x: origin.x, y: origin.y,
            width: size.width + pad * 2, height: size.height + pad * 2
        )
        // Clamp to view bounds so labels for off-screen windows don't draw outside
        guard !box.intersection(bounds).isNull else { return }

        let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        str.draw(in: box.insetBy(dx: pad, dy: pad))
    }
}
