/// What the card about a link opened in the background says:
/// `example.com (w) -> n`, the site, the workspace it was opened on when
/// that is known, and the one it opened in, or only the browser when no
/// window was picked. The rest of the link stays off the screen.
func linkNoticeText(site: String, from: String?, to: String?, browser: String) -> String {
    "\(site)\(from.map { " (\($0))" } ?? "") -> \(to ?? browser)"
}

/// Whether a focus report about the browser is the echo of a quiet delivery
/// and not something the user did. While the browser is borrowed every report
/// about it is ours; for a moment after, those that arrive with another
/// program in front are.
func isDeliveryEcho(reported pid: Int32, browser: Int32?, borrowing: Bool,
                    settling: Bool, frontmost: Int32?) -> Bool {
    guard pid == browser else { return false }
    return borrowing || (settling && frontmost != pid)
}
