/// The sentence that tells the user a link opened without them. `from` is
/// the workspace it was opened on, when that is known; `to` the one it
/// opened on, when a window was picked.
func linkNoticeText(from: String?, to: String?, browser: String) -> String {
    let who = from.map { "Worker on workspace \($0)" } ?? "A background command"
    let place = to.map { "\(browser) on workspace \($0)" } ?? "a link in \(browser)"
    return "\(who) opened \(place)"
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
