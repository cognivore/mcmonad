import Foundation

// The paired brain checks this before registering keys or changing windows.
let windowProtocolVersion = 22

enum WireKey: String, CodingKey {
    case protocolVersion
    case event, response, cmd, windowId, windowIds, pid, want
    case title, appName, bundleId, subrole, isDialog, isFixedSize, hasCloseButton, hasFullscreenButton
    case frame, frames, screens, hotkeyId, hotkeys, tag, x, y, on, snapshot, mode
    case seconds, label, workspace, id, timers, screenFrame, windows, bundleIds
    case senderPids, issued, args, reply, retarget, quiet, from
}

extension KeyedDecodingContainer where Key == WireKey {
    func distinctWindows<T: Decodable>(_ key: WireKey, by id: KeyPath<T, UInt32>) throws -> [T] {
        var entries = try nestedUnkeyedContainer(forKey: key)
        var result: [T] = []
        var seen = Set<UInt32>()
        while !entries.isAtEnd {
            let value = try entries.decode(T.self)
            guard seen.insert(value[keyPath: id]).inserted else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: self,
                    debugDescription: "Entry \(result.count + 1) repeats a window ID. Each window needs a single assignment."
                )
            }
            result.append(value)
        }
        return result
    }

    func windowTarget() throws -> (windowId: UInt32, pid: Int32) {
        guard let target = try windowTargetIfPresent() else {
            throw DecodingError.dataCorruptedError(
                forKey: .windowId, in: self,
                debugDescription: "This command needs a window ID and process ID. Both were absent."
            )
        }
        return target
    }

    // Only an absent pair requests the empty workspace. Never widen a partial target to that action.
    func windowTargetIfPresent() throws -> (windowId: UInt32, pid: Int32)? {
        let windowId = try decodeIfPresent(UInt32.self, forKey: .windowId)
        let pid = try decodeIfPresent(Int32.self, forKey: .pid)
        if windowId == nil && pid == nil { return nil }
        guard let windowId, windowId > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .windowId, in: self,
                debugDescription: "A window target needs a positive window ID. It was missing or zero."
            )
        }
        guard let pid, pid > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .pid, in: self,
                debugDescription: "A window target needs a positive process ID. It was missing or nonpositive."
            )
        }
        return (windowId, pid)
    }
}
