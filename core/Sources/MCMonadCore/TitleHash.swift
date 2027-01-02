import ApplicationServices
import CryptoKit
import Foundation
import MCWindowModel

/// Correlate readings within one process without retaining or logging titles.
/// A short digest can collide. Only the window ID and owner identify a window.
struct TitleHash: Equatable, Sendable {
    let value: String
    private init(_ value: String) { self.value = value }
    static let empty = TitleHash("empty")
    static let axerr = TitleHash("axerr")

    private static let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    @MainActor private static var cache: [UInt32: (pid: pid_t, digest: TitleHash)] = [:]

    // Lookups and invalidations run on the same actor as window events.
    @MainActor static func hash(
        _ target: WindowTarget,
        readTitle: (UInt32, pid_t) -> String? = {
            AXWindowService.findAXWindow(windowId: $0, pid: $1)?.read(kAXTitleAttribute).string
        }
    ) -> TitleHash {
        let windowId = target.windowId
        if let hit = cache[windowId], target.pid == hit.pid { return hit.digest }
        cache[windowId] = nil
        guard let title = readTitle(windowId, target.pid) else { return axerr }
        let result = digest(title)
        cache[windowId] = (target.pid, result)
        return result
    }

    @MainActor static func invalidate(windowId: UInt32) {
        cache[windowId] = nil
    }

    static func digest(_ title: String, salt: Data = salt) -> TitleHash {
        guard !title.isEmpty else { return empty }
        var hasher = SHA256()
        hasher.update(data: salt)
        hasher.update(data: Data(title.utf8))
        return TitleHash(hasher.finalize().prefix(4).map { String(format: "%02x", $0) }.joined())
    }
}
