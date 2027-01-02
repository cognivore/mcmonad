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
final class LauncherResults: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private(set) lazy var table: NSTableView = {
        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.allowsEmptySelection = false

        let column = NSTableColumn(identifier: .init("item"))
        column.width = LauncherPanel.panelWidth
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        return table
    }()
    private var selection = LauncherSelection(rows: [])

    func numberOfRows(in tableView: NSTableView) -> Int { selection.rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        selection.canSelect(row)
    }

    func canActivate(clickedRow: Int) -> Bool {
        clickedRow == table.selectedRow && selection.canSelect(clickedRow)
    }

    var selected: LauncherRow? {
        let index = table.selectedRow
        return selection.canSelect(index) ? selection.rows[index] : nil
    }

    var selectionMoved: Bool {
        table.selectedRow > (selection.preferred() ?? 0)
    }

    func replace(_ rows: [LauncherRow], preservingSelection: Bool = false) {
        let previous = preservingSelection ? table.selectedRow : -1
        // A later search may find a different app at the same path or PID.
        if rows.isEmpty { iconCache.removeAll() }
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
    private static let rowTextWidth: CGFloat = LauncherPanel.panelWidth - 2 * LauncherPanel.rowInset - iconSize - 10 - 14
    private static let rowPadding: CGFloat = 14
    private static let cellId = NSUserInterfaceItemIdentifier("spotlightRow")
    private static let titleFont = NSFont.systemFont(ofSize: 14)

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard selection.rows.indices.contains(row) else { return nil }
        let item = selection.rows[row]
        let cell = (tableView.makeView(withIdentifier: Self.cellId, owner: self)
                    as? NSTableCellView) ?? Self.makeCellView()
        cell.textField?.attributedStringValue = Self.rowText(item)
        cell.imageView?.image = icon(for: item.icon)
        return cell
    }

    /// Rows take the space their text needs: a long summary and its reason
    /// wrap rather than get cut, a plain window row stays one line tall.
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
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
        tf.font = titleFont
        tf.lineBreakMode = .byWordWrapping
        tf.maximumNumberOfLines = 0
        tf.preferredMaxLayoutWidth = rowTextWidth
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: LauncherPanel.rowInset),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: iconSize),
            iv.heightAnchor.constraint(equalToConstant: iconSize),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -LauncherPanel.rowInset),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private static let rowParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 1
        return p.copy() as? NSParagraphStyle ?? .default
    }()

    private static let titleAttributes: [NSAttributedString.Key: Any] = [
        .font: titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: rowParagraph,
    ]
    private static let detailAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: rowParagraph,
    ]
    private static let matchAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.5, weight: .bold), .foregroundColor: NSColor.systemOrange,
    ]

    /// Title plus Kagi-style detail line with matched words bold and orange.
    private static func rowText(_ item: LauncherRow) -> NSAttributedString {
        let text = NSMutableAttributedString(string: item.title, attributes: titleAttributes)
        guard let sub = item.detail else { return text }
        let base = text.length + 1
        text.append(NSAttributedString(string: "\n" + sub.text, attributes: detailAttributes))
        for r in sub.ranges {
            text.addAttributes(matchAttributes, range: NSRange(location: base + r.location, length: r.length))
        }
        return text
    }

    private var iconCache: [LauncherRow.Icon: NSImage] = [:]

    private func icon(for key: LauncherRow.Icon) -> NSImage? {
        if let cached = iconCache[key] { return cached }
        let source: NSImage? = switch key {
        case .file(let path): NSWorkspace.shared.icon(forFile: path)
        case .app(let pid): NSRunningApplication(processIdentifier: pid)?.icon
        case .symbol(let name): LauncherPanel.symbolImage(name, pointSize: 16)
        }
        guard let image = source?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: Self.iconSize, height: Self.iconSize)
        iconCache[key] = image
        return image
    }
}
