import AppKit
import MCNotice

/// The complete view tree, constructed lazily on first open.
@MainActor
final class LauncherPanel {
    let window: NSPanel
    let searchField = NSTextField()
    let micButton = NSButton()
    let hintLabel: NSTextField
    private let glyphView = NSImageView()
    private let modeLabel: NSTextField
    private let resultsScroll: NSScrollView
    private let transcriptScroll: NSScrollView
    private let transcriptView: NSTextView
    private let spinner = CAShapeLayer()

    static let panelWidth: CGFloat = 660
    private static let panelHeight: CGFloat = 460
    private static let bandHeight: CGFloat = 66
    private static let footHeight: CGFloat = 24
    static let rowInset: CGFloat = 16
    private static let topFraction: CGFloat = 0.20
    private static let transcriptFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let transcriptAttributes: [NSAttributedString.Key: Any] = [
        .font: transcriptFont,
        .foregroundColor: NSColor.secondaryLabelColor,
    ]

    init(results: LauncherResults) {
        let (panel, container) = HUDPanel.make(
            size: NSSize(width: Self.panelWidth, height: Self.panelHeight),
            cornerRadius: 12, interaction: .keyboard,
            borderColor: NSColor.white.withAlphaComponent(0.08)
        )
        let bandMidY = Self.panelHeight - Self.bandHeight / 2
        func bandRect(x: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
            NSRect(x: x, y: bandMidY - height / 2, width: width, height: height)
        }

        let iconSide: CGFloat = 26
        let modeWidth: CGFloat = 90
        let glyphX = Self.rowInset + 2
        let micX = Self.panelWidth - Self.rowInset - iconSide
        let modeX = micX - modeWidth - 8
        let fieldX = glyphX + iconSide + 12

        let scrollFrame = NSRect(
            x: 0, y: Self.footHeight,
            width: Self.panelWidth,
            height: Self.panelHeight - Self.bandHeight - Self.footHeight
        )
        // "Where is": a muted spinner behind the live transcript of what we
        // send the model and what it streams back. Both hidden until asked.
        let spinnerSide: CGFloat = 220
        let transcript = NSTextView(frame: NSRect(origin: .zero, size: scrollFrame.size))
        results.table.frame = scrollFrame

        window = panel
        modeLabel = Self.makeCaption(frame: bandRect(x: modeX, width: modeWidth, height: 18),
                                     weight: .semibold, alignment: .right)
        hintLabel = Self.makeCaption(
            frame: NSRect(x: Self.rowInset, y: 4, width: Self.panelWidth - 2 * Self.rowInset, height: Self.footHeight - 6),
            alignment: .center
        )
        let backdrop = NSView(frame: scrollFrame)
        backdrop.wantsLayer = true
        spinner.frame = NSRect(
            x: backdrop.bounds.midX - spinnerSide / 2, y: backdrop.bounds.midY - spinnerSide / 2,
            width: spinnerSide, height: spinnerSide
        )
        // A 288° arc with round caps, behind the transcript. Core Animation
        // turns it without waking the main thread to draw each frame.
        let unit = spinnerSide / 24
        let arc = CGMutablePath()
        arc.addArc(center: CGPoint(x: spinnerSide / 2, y: spinnerSide / 2), radius: 9 * unit,
                   startAngle: 0, endAngle: -1.6 * .pi, clockwise: true)
        spinner.path = arc
        spinner.lineWidth = 2 * unit
        spinner.lineCap = .round
        spinner.fillColor = nil
        spinner.strokeColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
        spinner.actions = ["hidden": NSNull()]
        backdrop.layer?.addSublayer(spinner)
        resultsScroll = Self.makeScrollView(frame: scrollFrame, document: results.table)
        transcriptView = transcript
        transcriptScroll = Self.makeScrollView(frame: scrollFrame, document: transcript, hidden: true)

        glyphView.frame = bandRect(x: glyphX, width: iconSide, height: iconSide)
        glyphView.contentTintColor = .secondaryLabelColor
        glyphView.imageScaling = .scaleProportionallyUpOrDown

        micButton.frame = bandRect(x: micX, width: iconSide, height: iconSide)
        micButton.bezelStyle = .regularSquare
        micButton.isBordered = false
        micButton.imagePosition = .imageOnly
        updateMicButton(listening: false)

        // A drawingRect override here once crashed at the Objective-C to
        // MainActor boundary during a CATransaction. Centre the field by
        // measuring its natural height off a sample with an ascender and
        // descender instead, so the height does not depend on typed text.
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 28, weight: .light)
        searchField.textColor = .labelColor
        searchField.usesSingleLineMode = true
        searchField.cell?.wraps = false
        searchField.cell?.isScrollable = true
        searchField.lineBreakMode = .byTruncatingTail
        searchField.stringValue = "Ag"
        searchField.sizeToFit()
        let fieldHeight = ceil(searchField.frame.height)
        searchField.stringValue = ""
        searchField.frame = bandRect(x: fieldX, width: modeX - fieldX - 8, height: fieldHeight)

        let divider = NSBox(frame: NSRect(x: 0, y: Self.panelHeight - Self.bandHeight, width: Self.panelWidth, height: 1))
        divider.boxType = .separator
        spinner.isHidden = true

        transcriptView.isEditable = false
        transcriptView.isSelectable = true
        transcriptView.drawsBackground = false
        transcriptView.font = Self.transcriptFont
        transcriptView.textColor = .secondaryLabelColor
        transcriptView.textContainerInset = NSSize(width: Self.rowInset - 4, height: 8)
        transcriptView.isVerticallyResizable = true
        transcriptView.isHorizontallyResizable = false
        transcriptView.autoresizingMask = [.width]
        transcriptView.textContainer?.widthTracksTextView = true
        transcriptView.textContainer?.containerSize = NSSize(width: scrollFrame.width, height: .greatestFiniteMagnitude)

        let subviews: [NSView] = [
            glyphView, micButton, modeLabel, searchField, divider, hintLabel,
            backdrop, resultsScroll, transcriptScroll,
        ]
        for subview in subviews { container.addSubview(subview) }
    }

    static func symbolImage(_ name: String, pointSize: CGFloat, accessibility: String? = nil) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: accessibility)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular))
    }

    private static func makeCaption(frame: NSRect, weight: NSFont.Weight = .regular,
                                    alignment: NSTextAlignment) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.frame = frame
        label.font = .systemFont(ofSize: 11, weight: weight)
        label.textColor = .tertiaryLabelColor
        label.alignment = alignment
        return label
    }

    private static func makeScrollView(frame: NSRect, document: NSView, hidden: Bool = false) -> NSScrollView {
        let scroll = NSScrollView(frame: frame)
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = document
        scroll.isHidden = hidden
        return scroll
    }

    func positionAtPointer() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        HUDPanel.stack([window], anchor: .topCenter(topFraction: Self.topFraction), on: screen)
    }

    func showHeading(for page: LauncherPage, mode: LauncherMode) {
        let (glyphName, placeholder, modeText) = page.heading(mode: mode)
        glyphView.image = Self.symbolImage(glyphName, pointSize: 20, accessibility: modeText)
        searchField.placeholderString = placeholder
        modeLabel.stringValue = modeText.uppercased()
    }

    func updateMicButton(listening: Bool) {
        micButton.image = Self.symbolImage(listening ? "mic.fill" : "mic", pointSize: 18, accessibility: "Voice")
        micButton.contentTintColor = listening ? .systemRed : .secondaryLabelColor
    }

    func setBusy(_ busy: Bool) {
        guard spinner.isHidden == busy else { return }
        spinner.isHidden = !busy
        guard busy else { return spinner.removeAnimation(forKey: "turn") }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.byValue = -2 * Double.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        spinner.add(turn, forKey: "turn")
    }

    func beginTranscript() {
        setTranscriptVisible(true)
        setBusy(true)
    }

    func showResults() {
        setTranscriptVisible(false)
    }

    private func setTranscriptVisible(_ visible: Bool) {
        transcriptView.string = ""
        transcriptScroll.isHidden = !visible
        resultsScroll.isHidden = visible
    }

    func appendTranscript(_ text: String) {
        guard let storage = transcriptView.textStorage else { return }
        storage.append(NSAttributedString(string: text, attributes: Self.transcriptAttributes))
        transcriptView.scrollToEndOfDocument(nil)
    }
}
