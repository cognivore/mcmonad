import AppKit

/// A borderless panel that becomes key so its embedded search field can
/// receive keystrokes. mcmonad-core runs as an `.accessory` app, so we
/// also `NSApp.activate` before showing it.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The complete view tree, constructed lazily on first open.
@MainActor
final class LauncherPanel {
    let window: KeyablePanel
    let searchField = NSTextField()
    let micButton = NSButton()
    let hintLabel = NSTextField(labelWithString: "")
    private let glyphView = NSImageView()
    private let modeLabel = NSTextField(labelWithString: "")
    private let resultsScroll = NSScrollView()
    private let transcriptScroll = NSScrollView()
    private let transcriptView: NSTextView
    private let spinner: SpinnerView

    static let panelWidth: CGFloat = 660
    private static let panelHeight: CGFloat = 460
    private static let bandHeight: CGFloat = 66
    private static let footHeight: CGFloat = 24
    static let rowInset: CGFloat = 16
    private static let topFraction: CGFloat = 0.20

    init(results: LauncherResults) {
        let frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        let panel = KeyablePanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        self.window = panel
        panel.appearance = NSAppearance(named: .vibrantDark)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = NSVisualEffectView(frame: frame)
        container.material = .hudWindow
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        panel.contentView = container

        // Results table.
        let scrollFrame = NSRect(
            x: 0, y: Self.footHeight,
            width: Self.panelWidth,
            height: Self.panelHeight - Self.bandHeight - Self.footHeight
        )
        // "Where is": a muted spinner behind the live transcript of what we
        // send the model and what it streams back. Both hidden until asked.
        let spinnerSide: CGFloat = 220
        spinner = SpinnerView(frame: NSRect(
            x: scrollFrame.midX - spinnerSide / 2,
            y: scrollFrame.midY - spinnerSide / 2,
            width: spinnerSide, height: spinnerSide
        ))
        transcriptView = NSTextView(frame: NSRect(origin: .zero, size: scrollFrame.size))

        arrangeHeader(in: container)
        arrangeResults(results.table, in: container, frame: scrollFrame)
        arrangeTranscript(in: container, frame: scrollFrame)
    }

    private func arrangeHeader(in container: NSView) {
        // Leading mode glyph.
        let glyphSize: CGFloat = 26
        let glyph = glyphView
        glyph.frame = NSRect(
            x: Self.rowInset + 2,
            y: Self.panelHeight - Self.bandHeight / 2 - glyphSize / 2,
            width: glyphSize, height: glyphSize
        )
        glyph.contentTintColor = .secondaryLabelColor
        glyph.imageScaling = .scaleProportionallyUpOrDown
        container.addSubview(glyph)

        // Mic button (trailing).
        let micSize: CGFloat = 26
        let mic = micButton
        mic.frame = NSRect(
            x: Self.panelWidth - Self.rowInset - micSize,
            y: Self.panelHeight - Self.bandHeight / 2 - micSize / 2,
            width: micSize, height: micSize
        )
        mic.bezelStyle = .regularSquare
        mic.isBordered = false
        mic.imagePosition = .imageOnly
        mic.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Voice")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        mic.contentTintColor = .secondaryLabelColor
        container.addSubview(mic)

        // Mode label (between field and mic).
        let modeW: CGFloat = 90
        let modeLbl = modeLabel
        modeLbl.frame = NSRect(
            x: mic.frame.minX - modeW - 8,
            y: Self.panelHeight - Self.bandHeight / 2 - 9,
            width: modeW, height: 18
        )
        modeLbl.font = .systemFont(ofSize: 11, weight: .semibold)
        modeLbl.textColor = .tertiaryLabelColor
        modeLbl.alignment = .right
        container.addSubview(modeLbl)

        // Search field.
        //
        // A drawingRect override here once crashed at the Objective-C to
        // MainActor boundary during a CATransaction. Centre the field by
        // measuring its natural height instead.
        let fieldX = glyph.frame.maxX + 12
        let fieldW = modeLbl.frame.minX - fieldX - 8
        let field = searchField
        field.frame = NSRect(
            x: fieldX,
            y: Self.panelHeight - Self.bandHeight,
            width: fieldW,
            height: Self.bandHeight
        )
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 28, weight: .light)
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail

        // Measure the natural line height off a sample with both an
        // ascender and a descender, so the result doesn't depend on what
        // the user has typed (an empty field measures short), then centre
        // that height in the band.
        field.stringValue = "Ag"
        field.sizeToFit()
        let fieldH = ceil(field.frame.height)
        field.stringValue = ""
        field.frame = NSRect(
            x: fieldX,
            y: Self.panelHeight - Self.bandHeight / 2 - fieldH / 2,
            width: fieldW,
            height: fieldH
        )

        container.addSubview(field)

        // Divider under the band.
        let divider = NSBox(frame: NSRect(
            x: 0, y: Self.panelHeight - Self.bandHeight,
            width: Self.panelWidth, height: 1
        ))
        divider.boxType = .separator
        container.addSubview(divider)

        // Footer hint.
        let foot = hintLabel
        foot.frame = NSRect(x: Self.rowInset, y: 4,
                            width: Self.panelWidth - 2 * Self.rowInset, height: Self.footHeight - 6)
        foot.font = .systemFont(ofSize: 11)
        foot.textColor = .tertiaryLabelColor
        foot.alignment = .center
        container.addSubview(foot)
    }

    private func arrangeResults(_ table: NSTableView, in container: NSView, frame: NSRect) {
        let scroll = resultsScroll
        scroll.frame = frame
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false

        table.frame = frame
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = LauncherResults.rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.selectionHighlightStyle = .regular
        table.style = .plain
        table.allowsEmptySelection = false
        table.allowsMultipleSelection = false

        let col = NSTableColumn(identifier: .init("item"))
        col.width = frame.width
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)

        scroll.documentView = table
        container.addSubview(scroll)
    }

    private func arrangeTranscript(in container: NSView, frame: NSRect) {
        spinner.isHidden = true
        container.addSubview(spinner)
        let tScroll = transcriptScroll
        tScroll.frame = frame
        tScroll.hasVerticalScroller = true
        tScroll.drawsBackground = false
        tScroll.borderType = .noBorder
        tScroll.automaticallyAdjustsContentInsets = false
        let tv = transcriptView
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textColor = .secondaryLabelColor
        tv.textContainerInset = NSSize(width: Self.rowInset - 4, height: 8)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: frame.width, height: .greatestFiniteMagnitude)
        tScroll.documentView = tv
        tScroll.isHidden = true
        container.addSubview(tScroll)
    }

    func positionAtPointer() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        guard let vis = screen?.visibleFrame else { return }
        let x = vis.midX - Self.panelWidth / 2
        let y = vis.maxY - Self.panelHeight - vis.height * Self.topFraction
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func showHeading(for page: LauncherPage, mode: LauncherMode) {
        let (glyphName, placeholder, modeText) = page.heading(mode: mode)
        let symbolCfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        glyphView.image = NSImage(systemSymbolName: glyphName, accessibilityDescription: modeText)?
            .withSymbolConfiguration(symbolCfg)
        searchField.placeholderString = placeholder
        modeLabel.stringValue = modeText.uppercased()
    }

    func updateMicButton(listening: Bool) {
        let name = listening ? "mic.fill" : "mic"
        micButton.image = NSImage(systemSymbolName: name, accessibilityDescription: "Voice")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        micButton.contentTintColor = listening ? .systemRed : .secondaryLabelColor
    }

    func setBusy(_ busy: Bool) {
        if busy { spinner.start() } else { spinner.stop() }
    }

    func beginTranscript() {
        transcriptView.string = ""
        transcriptScroll.isHidden = false
        resultsScroll.isHidden = true
        spinner.start()
    }

    func showResults() {
        transcriptScroll.isHidden = true
        resultsScroll.isHidden = false
        transcriptView.string = ""
    }

    func appendTranscript(_ text: String) {
        guard let storage = transcriptView.textStorage else { return }
        storage.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        transcriptView.scrollToEndOfDocument(nil)
    }
}
