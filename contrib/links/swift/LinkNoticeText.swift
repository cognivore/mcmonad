/// A site or executable name, the source workspace when known, and the
/// destination. The rest of the link or executable path stays off screen.
func placementText(sender: String, from: String?, to: String) -> String {
    "\(sender)\(from.map { " (\($0))" } ?? "") -> \(to)"
}

/// A background link can land in the browser without a known workspace.
func linkNoticeText(site: String, from: String?, to: String?, browser: String) -> String {
    placementText(sender: site, from: from, to: to ?? browser)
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
