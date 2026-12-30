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
        guard let row = selection.preferred(keeping: previous) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    func move(_ direction: LauncherSelection.Direction) {
        guard let next = selection.move(from: table.selectedRow, direction) else { return }
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    static let rowHeight: CGFloat = 34
    /// Width the row text wraps in: panel minus insets, icon, gap, scroller.
    private static let rowTextWidth: CGFloat = LauncherPanel.panelWidth - 2 * rowInset - 22 - 10 - 14
    private static let rowPadding: CGFloat = 14
    private static let rowInset = LauncherPanel.rowInset
    private static let cellId = NSUserInterfaceItemIdentifier("spotlightRow")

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
            iv.widthAnchor.constraint(equalToConstant: 22),
            iv.heightAnchor.constraint(equalToConstant: 22),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -rowInset),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// Kagi-style: the matched words bold and orange inside a dimmer line.
    private static func highlighted(_ text: String, ranges: [NSRange]) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        for r in ranges where r.location >= 0 && NSMaxRange(r) <= s.length {
            s.addAttributes([
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: NSColor.systemOrange,
            ], range: r)
        }
        return s
    }

    private static let rowParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 1
        return p
    }()

    private static func rowText(_ item: LauncherRow) -> NSAttributedString {
        let s = NSMutableAttributedString(string: item.title, attributes: [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.labelColor,
        ])
        if let sub = item.detail {
            s.append(NSAttributedString(string: "\n"))
            s.append(highlighted(sub.text, ranges: sub.ranges))
        }
        s.addAttribute(.paragraphStyle, value: rowParagraph, range: NSRange(location: 0, length: s.length))
        return s
    }

    /// Icon caches.
    private var appIconCache: [String: NSImage] = [:]
    private var pidIconCache: [pid_t: NSImage] = [:]

    private func appIcon(for app: AppIndex.AppEntry) -> NSImage {
        let path = app.url.path
        if let cached = appIconCache[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 22, height: 22)
        appIconCache[path] = icon
        return icon
    }

    private func windowIcon(pid: Int32) -> NSImage? {
        if let cached = pidIconCache[pid] { return cached }
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
        icon.size = NSSize(width: 22, height: 22)
        pidIconCache[pid] = icon
        return icon
    }

    private func symbolIcon(_ name: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        img?.size = NSSize(width: 22, height: 22)
        return img
    }

    private func icon(for item: LauncherRow) -> NSImage? {
        switch item.action {
        case .launchApp(let app):       return appIcon(for: app)
        case .newWindow(let app):       return appIcon(for: app)
        case .focusWindow(_, let pid):  return windowIcon(pid: pid)
        case .timer:                    return symbolIcon("timer")
        case .screenshot:               return symbolIcon("camera")
        case .whereIs, .whatsUp:        return symbolIcon("sparkles")
        case .viewWorkspace:            return symbolIcon("rectangle.3.group")
        case .setScreenRole:            return symbolIcon("display.2")
        case .later(_, let symbol):     return symbolIcon(symbol)
        case .startAwake, .stopAwake:   return symbolIcon("cup.and.saucer")
        case .hint:                     return symbolIcon("info.circle")
        }
    }
}
