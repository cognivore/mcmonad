import AppKit

/// Keyboard traversal and reloads share one rule: information rows cannot be selected.
struct LauncherSelection {
    enum Direction { case up, down }

    let rows: [LauncherRow]

    func canSelect(_ row: Int) -> Bool {
        rows.indices.contains(row) && rows[row].activatable
    }

    func preferred(keeping row: Int = -1) -> Int? {
        canSelect(row) ? row : rows.firstIndex(where: \.activatable)
    }

    func move(from row: Int, _ direction: Direction) -> Int? {
        guard let current = preferred(keeping: row) else { return nil }
        switch direction {
        case .down: return rows[(current + 1)...].firstIndex(where: \.activatable) ?? current
        case .up: return rows[..<current].lastIndex(where: \.activatable) ?? current
        }
    }
}

/// Owns the table's rows, selection and rendering. Only visible rows request icons.
@MainActor
final class LauncherResults {
    lazy var table = NSTableView()
    private(set) var selection = LauncherSelection(rows: [])

    var selected: LauncherRow? {
        let index = table.selectedRow
        return selection.canSelect(index) ? selection.rows[index] : nil
    }

    var selectionMoved: Bool {
        table.selectedRow > (selection.preferred() ?? 0)
    }

    func replace(_ rows: [LauncherRow], preservingSelection: Bool = false) {
        let previous = preservingSelection ? table.selectedRow : -1
        selection = LauncherSelection(rows: rows)
        table.reloadData()
        if let row = selection.preferred(keeping: previous) { select(row) }
    }

    func move(_ direction: LauncherSelection.Direction) {
        if let next = selection.move(from: table.selectedRow, direction) {
            select(next, scrolling: true)
        }
    }

    private func select(_ row: Int, scrolling: Bool = false) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        if scrolling { table.scrollRowToVisible(row) }
    }

    static let rowHeight: CGFloat = 34
    private static let iconSize: CGFloat = 22
    /// Width the row text wraps in: panel minus insets, icon, gap, scroller.
    private static let rowTextWidth: CGFloat = LauncherPanel.panelWidth - 2 * rowInset - iconSize - 10 - 14
    private static let rowPadding: CGFloat = 14
    private static let rowInset = LauncherPanel.rowInset
    private static let cellId = NSUserInterfaceItemIdentifier("spotlightRow")
    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)

    func cell(in tableView: NSTableView, row: Int) -> NSView? {
        guard selection.rows.indices.contains(row) else { return nil }
        let item = selection.rows[row]
        let cell = (tableView.makeView(withIdentifier: Self.cellId, owner: self)
                    as? NSTableCellView) ?? Self.makeCellView()
        cell.textField?.attributedStringValue = Self.rowText(item)
        cell.imageView?.image = icon(for: item)
        return cell
    }

    /// Rows take the space their text needs: a long summary and its reason
    /// wrap rather than get cut, a plain window row stays one line tall.
    func height(of row: Int) -> CGFloat {
        guard selection.rows.indices.contains(row) else { return Self.rowHeight }
        let needed = Self.rowText(selection.rows[row]).boundingRect(
            with: NSSize(width: Self.rowTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height
        return max(Self.rowHeight, ceil(needed) + Self.rowPadding)
    }

    private static func makeCellView() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = cellId

        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.imageScaling = .scaleProportionallyDown
        cell.addSubview(iv)
        cell.imageView = iv

        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 14)
        tf.lineBreakMode = .byWordWrapping
        tf.maximumNumberOfLines = 0
        tf.preferredMaxLayoutWidth = rowTextWidth
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: rowInset),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: iconSize),
            iv.heightAnchor.constraint(equalToConstant: iconSize),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -rowInset),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private static let rowParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 1
        return p
    }()

    /// Title plus Kagi-style detail line with matched words bold and orange.
    private static func rowText(_ item: LauncherRow) -> NSAttributedString {
        let s = NSMutableAttributedString(string: item.title, attributes: [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.labelColor,
        ])
        if let sub = item.detail {
            let base = s.length + 1
            s.append(NSAttributedString(string: "\n" + sub.text, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            let subLength = (sub.text as NSString).length
            for r in sub.ranges where r.location >= 0 && NSMaxRange(r) <= subLength {
                s.addAttributes([
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                    .foregroundColor: NSColor.systemOrange,
                ], range: NSRange(location: base + r.location, length: r.length))
            }
        }
        s.addAttribute(.paragraphStyle, value: rowParagraph, range: NSRange(location: 0, length: s.length))
        return s
    }

    private enum Icon: Hashable {
        case file(String), app(pid_t), symbol(String)
    }

    private var iconCache: [Icon: NSImage] = [:]

    private func icon(for item: LauncherRow) -> NSImage? {
        let key: Icon = switch item.action {
        case .launchApp(let app), .newWindow(let app): .file(app.url.path)
        case .focusWindow(_, let pid): .app(pid)
        case .timer: .symbol("timer")
        case .screenshot: .symbol("camera")
        case .whereIs, .whatsUp: .symbol("sparkles")
        case .viewWorkspace: .symbol("rectangle.3.group")
        case .setScreenRole: .symbol("display.2")
        case .later(_, let symbol): .symbol(symbol)
        case .startAwake, .stopAwake: .symbol("cup.and.saucer")
        case .hint: .symbol("info.circle")
        }
        if let cached = iconCache[key] { return cached }
        let image: NSImage? = switch key {
        case .file(let path): NSWorkspace.shared.icon(forFile: path)
        case .app(let pid): NSRunningApplication(processIdentifier: pid)?.icon
        case .symbol(let name):
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(Self.symbolConfig)
        }
        image?.size = NSSize(width: Self.iconSize, height: Self.iconSize)
        iconCache[key] = image
        return image
    }
}
