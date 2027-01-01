import ApplicationServices
import CryptoKit
import Foundation

/// Correlate readings within one process without retaining or logging titles.
/// A short digest can collide. Only the window ID and owner identify a window.
enum TitleHash {
    static let empty = "empty"
    static let axerr = "axerr"

    private static let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    @MainActor private static var cache: [UInt32: (pid: pid_t, digest: String)] = [:]

    // Lookups and invalidations run on the same actor as window events.
    @MainActor static func hash(
        windowId: UInt32, pid: pid_t? = nil,
        resolvePid: (UInt32) -> pid_t? = { SkyLightQuery.queryWindow($0)?.pid },
        readTitle: (UInt32, pid_t) -> String? = {
            AXWindowService.findAXWindow(windowId: $0, pid: $1)?.read(kAXTitleAttribute).string
        }
    ) -> String {
        if let hit = cache[windowId], pid == nil || pid == hit.pid { return hit.digest }
        cache[windowId] = nil
        guard let owner = pid ?? resolvePid(windowId),
              let title = readTitle(windowId, owner) else { return axerr }
        let result = digest(title)
        cache[windowId] = (owner, result)
        return result
    }

    @MainActor static func invalidate(windowId: UInt32) {
        cache[windowId] = nil
    }

    static func digest(_ title: String, salt: Data = salt) -> String {
        guard !title.isEmpty else { return empty }
        var hasher = SHA256()
        hasher.update(data: salt)
        hasher.update(data: Data(title.utf8))
        return hasher.finalize().prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
