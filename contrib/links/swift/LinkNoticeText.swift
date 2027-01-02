/// A site or executable name, the source workspace when known, and the
/// destination. The rest of the link or executable path stays off screen.
func placementText(sender: String, from: String?, to: String) -> String {
    "\(sender)\(from.map { " (\($0))" } ?? "") -> \(to)"
}

/// A background link can land in the browser without a known workspace.
func linkNoticeText(site: String, from: String?, to: String?, browser: String) -> String {
    placementText(sender: site, from: from, to: to ?? browser)
}
