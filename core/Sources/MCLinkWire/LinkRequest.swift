import Foundation

/// A link some program asked macOS to open, on its way to the browser.
/// Only what a browser is asked to open from outside: http and https.
public struct WebLink: Sendable, Equatable {
    public let url: URL
    /// As in the query socket: longer is not a link anyone clicked.
    public static let maxLength = 32 * 1024

    public init?(_ text: String) {
        guard text.utf8.count <= Self.maxLength, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
        else { return nil }
        self.url = url
    }
}

/// What the helper sends mcmonad-core over the query socket, as one line of
/// JSON: the link, and the processes behind it, nearest first (none when the
/// program had exited before it could be looked up).
public struct OpenLinkRequest: Codable, Sendable, Equatable {
    public let openLink: String
    public let senderPids: [Int32]

    public init(link: WebLink, senderPids: [Int32]) {
        openLink = link.url.absoluteString
        self.senderPids = senderPids
    }
}

/// Whether mcmonad-core took the link. When it did not, the helper hands it
/// to the browser itself.
public struct OpenLinkResponse: Codable, Sendable, Equatable {
    public let accepted: Bool
    public init(accepted: Bool) { self.accepted = accepted }
}

public enum LinkPaths {
    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/mcmonad", isDirectory: true)
    public static let socket = directory.appendingPathComponent("query.sock").path
    /// The bundle identifier of the browser behind mcmonad, written by
    /// mcmonad-core so links still open while it is not running.
    public static let browser = directory.appendingPathComponent("link-browser")
}

/// The process and its ancestors, nearest first, up to launchd. Empty when
/// the process no longer exists.
public func ancestry(of pid: pid_t, parent: (pid_t) -> pid_t? = parentPid) -> [Int32] {
    var chain: [Int32] = []
    var next = pid
    while next > 1, chain.count < 64, !chain.contains(next), let up = parent(next) {
        chain.append(next)
        next = up
    }
    return chain
}

public func parentPid(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}
