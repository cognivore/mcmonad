import AppKit
import CoreFoundation
import Darwin
import os

/// A flat index of launchable macOS applications, used by the Spotlight
/// command runner to fuzzy-match an app name ("chrome", "librewolf") and
/// launch it.
///
/// The index is a shallow scan of the conventional application directories
/// (plus one level of nesting, to catch grouped folders like "Nix Apps" or
/// "Utilities"). It is rebuilt lazily at most once a minute so opening
/// the launcher repeatedly does not re-walk the filesystem every time, but a
/// freshly installed app shows up within a minute.
///
/// Launching is a pure side effect (`NSWorkspace.openApplication`); the new
/// window arrives back through the normal SkyLight `window-created` path and
/// is managed like any other. Nothing about app launch touches the StackSet,
/// so — unlike window focus — it does not round-trip through Haskell.
@MainActor
struct AppIndex {
    // nonisolated so the NSWorkspace.openApplication completion (a Sendable
    // closure that runs off the main actor) can log launch failures.
    nonisolated private static let logger = Logger(
        subsystem: "com.mcmonad.core",
        category: "AppIndex"
    )

    /// One launchable application.
    struct AppEntry {
        let name: String        // display name, e.g. "Google Chrome"
        let url: URL            // bundle URL
        let bundleId: String?
        let haystack: String    // lowercased name + bundle id, for fuzzy match
    }

    private let roots: [String]
    private var cache: (until: ContinuousClock.Instant, apps: [AppEntry])?

    // In priority order. A user's copy shadows a system one.
    init(roots: [String] = [
        NSHomeDirectory() + "/Applications",
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
        "/System/Applications/Utilities",
        "/System/Library/CoreServices/Applications",
    ]) {
        self.roots = roots
    }

    mutating func applications(at now: ContinuousClock.Instant = .now) -> [AppEntry] {
        if let cache, now < cache.until { return cache.apps }
        let fm = FileManager.default
        var result: [AppEntry] = []

        // Follow aliases, including app bundles reached via a Nix Apps symlink.
        struct File: Hashable {
            let device: dev_t
            let inode: ino_t
        }
        var names = Set<String>()
        var seen = Set<File>()

        func visit(_ directory: String, descend: Bool) {
            guard let items = try? fm.contentsOfDirectory(atPath: directory) else { return }
            for item in items {
                let path = directory + "/" + item
                guard item.hasSuffix(".app") else {
                    if descend { visit(path, descend: false) }
                    continue
                }
                var file = stat()
                guard stat(path, &file) == 0, file.st_mode & S_IFMT == S_IFDIR else { continue }
                let bundle = File(device: file.st_dev, inode: file.st_ino)
                guard !seen.contains(bundle) else { continue }
                let name = fm.displayName(atPath: path)
                guard names.insert(name.lowercased()).inserted else { continue }
                seen.insert(bundle)
                // Bundle(url:) can keep the old identifier after a same-path upgrade.
                let url = URL(fileURLWithPath: path, isDirectory: true)
                let info = CFBundleCopyInfoDictionaryInDirectory(url as CFURL) as NSDictionary?
                let id = info?["CFBundleIdentifier"] as? String
                result.append(AppEntry(name: name, url: url, bundleId: id,
                                       haystack: "\(name) \(id ?? "")".lowercased()))
            }
        }
        for root in roots { visit(root, descend: true) }
        result.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        cache = (now.advanced(by: .seconds(60)), result)
        Self.logger.info("AppIndex rebuilt: \(result.count, privacy: .public) apps")
        return result
    }

    /// Launch an application bundle, bringing it to the foreground. The
    /// resulting window flows back through SkyLight and is managed normally.
    static func launch(_ entry: AppEntry) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        // openApplication's completion fires on a background queue — capture
        // only Sendable values and mark @Sendable so the compiler doesn't
        // infer main-actor isolation (which would trap at runtime).
        NSWorkspace.shared.openApplication(at: entry.url, configuration: cfg) { @Sendable _, err in
            if let err {
                Self.logger.error(
                    "launch failed for \(entry.name, privacy: .private): \(err.localizedDescription, privacy: .private)"
                )
            }
        }
    }
}
