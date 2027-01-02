import CoreGraphics
import MCWindowModel
import Foundation
import os

// NSNumber bridging also accepts CFBoolean as 0 or 1. Neither value
// describes a window, process, layer or AX number in that representation.
func cfNumber(_ value: Any?) -> NSNumber? {
    guard let raw = value as AnyObject?, CFGetTypeID(raw) == CFNumberGetTypeID() else { return nil }
    return raw as? NSNumber
}

extension WindowTarget {
    init?(record: [String: Any]) {
        guard let id = cfNumber(record[kCGWindowNumber as String]) as? UInt32,
              let pid = cfNumber(record[kCGWindowOwnerPID as String]) as? Int32 else { return nil }
        self.init(observed: (id, pid))
    }

    func matches(_ window: WindowSnapshot) -> Bool {
        window.windowId == windowId && window.pid == pid
    }

    // Read identity and geometry from one iterator position. A managed
    // window can lose its document flags transiently during a Space change.
    func resolve(using observe: (UInt32) -> SkyLightQuery.Observation = SkyLightQuery.observe) -> WindowSnapshot? {
        guard case .present(let value) = observe(windowId), matches(value),
              value.frame.hasOrderedFiniteEdges else { return nil }
        return value
    }

    /// Check just before activation, including after a Space animation.
    /// Use AX only if SkyLight could not answer. Visibility flags can
    /// change during fullscreen transitions without a change of owner.
    func isCurrent(observe: (UInt32) -> SkyLightQuery.Observation = SkyLightQuery.observe,
                   viaAX: (UInt32, Int32) -> Bool = { AXWindowService.findAXWindow(windowId: $0, pid: $1) != nil }) -> Bool {
        switch observe(windowId) {
        case .present(let window): return matches(window)
        case .gone: return false
        case .unavailable: return viaAX(windowId, pid)
        }
    }
}

extension WindowSnapshot {
    /// The document filter is shared by enumeration and individual lookups.
    /// A live window can fail it while moving between fullscreen Spaces.
    func isClientWindow(of server: pid_t) -> Bool { pid != server && isDocument }

    var isDocument: Bool {
        guard windowId != 0, pid > 0, parentId == 0,
              level == 0 || level == 3 || level == 8,
              attributes & 0x2 != 0 || tags & 0x0040_0000_0000_0000 != 0
        else { return false }
        let document = tags & 0x1 != 0
        let floatingModal = tags & 0x2 != 0 && tags & 0x8000_0000 != 0
        return document || floatingModal
    }
}

enum SkyLightQuery {
    private static let logger = Logger(subsystem: "com.mcmonad.core", category: "SkyLightQuery")

    enum Failure: String, Error {
        case disconnected = "No WindowServer connection is available"
        case query = "SkyLight did not create the window query"
        case iterator = "SkyLight did not return a window iterator"
        case identity = "SkyLight did not confirm the requested window and its owner"
    }

    /// Only a successful lookup can prove that a window is gone.
    enum Observation: Equatable {
        case unavailable(Failure)
        case gone
        case present(WindowSnapshot)
    }

    static func clientWindows() -> [WindowSnapshot] {
        do {
            return try withIterator(for: nil) { sky, iterator in
                let server = getpid()
                var results: [WindowSnapshot] = []
                while sky.iteratorAdvance(iterator) {
                    let window = snapshot(sky, iterator)
                    if window.isClientWindow(of: server) { results.append(window) }
                }
                return results
            }
        } catch {
            logger.error("Window enumeration failed. \(error.rawValue, privacy: .public). Will retry.")
            return []
        }
    }

    static func queryWindow(_ windowId: UInt32) -> WindowSnapshot? {
        guard case .present(let window) = observe(windowId), window.isDocument else { return nil }
        return window
    }

    static func observe(_ windowId: UInt32) -> Observation {
        do {
            return try withIterator(for: windowId) { sky, iterator in
                guard sky.iteratorAdvance(iterator) else { return .gone }
                let window = snapshot(sky, iterator)
                guard window.windowId == windowId, window.pid > 0 else { return .unavailable(.identity) }
                return .present(window)
            }
        } catch {
            return .unavailable(error)
        }
    }

    static func windowNumber(_ id: UInt32) -> NSNumber {
        // The SkyLight array uses signed 32-bit CFNumbers for unsigned CGWindowIDs.
        NSNumber(value: Int32(bitPattern: id))
    }

    private static func withIterator<R>(
        for id: UInt32?, _ read: (SkyLight, CFTypeRef) -> R
    ) throws(Failure) -> R {
        let sky = SkyLight.shared
        let cid = sky.getMainConnectionID()
        guard cid != 0 else { throw .disconnected }
        let windows = id.map { [windowNumber($0)] } ?? []
        // Both private APIs return owned references. Keep the query alive
        // for the whole traversal and release the iterator first.
        guard let query = sky.queryWindows(cid, windows as CFArray, id == nil ? 0 : 1) else { throw .query }
        defer { query.release() }
        guard let iterator = sky.queryResultCopyWindows(query.takeUnretainedValue()) else { throw .iterator }
        defer { iterator.release() }
        return read(sky, iterator.takeUnretainedValue())
    }

    private static func snapshot(_ sky: SkyLight, _ iterator: CFTypeRef) -> WindowSnapshot {
        WindowSnapshot(
            windowId: sky.iteratorGetWindowID(iterator),
            pid: sky.iteratorGetPID(iterator),
            frame: sky.iteratorGetBounds(iterator),
            level: sky.iteratorGetLevel(iterator),
            tags: sky.iteratorGetTags(iterator),
            attributes: sky.iteratorGetAttributes(iterator),
            parentId: sky.iteratorGetParentID(iterator)
        )
    }
}
