import Foundation
import CoreGraphics

// MARK: - FlatRect: CGRect wire format as {"x":0,"y":0,"w":800,"h":600}

/// Codable wrapper for CGRect that serializes as flat {x,y,w,h} instead of
/// the system's nested {origin:{x,y},size:{width,height}} format.
package struct FlatRect: Codable, Sendable {
    package let x: CGFloat
    package let y: CGFloat
    package let w: CGFloat
    package let h: CGFloat

    package init(_ rect: CGRect) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.w = rect.size.width
        self.h = rect.size.height
    }

    package var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - WindowInfo

package struct WindowInfo: Sendable {
    package let windowId: UInt32
    package let pid: Int32
    package let title: String?
    package let appName: String?
    package let bundleId: String?
    package let subrole: String?
    package let isDialog: Bool
    package let isFixedSize: Bool
    package let hasCloseButton: Bool
    package let hasFullscreenButton: Bool
    package let frame: CGRect

    package init(
        windowId: UInt32, pid: Int32, title: String?, appName: String?, bundleId: String?,
        subrole: String?, isDialog: Bool, isFixedSize: Bool, hasCloseButton: Bool,
        hasFullscreenButton: Bool, frame: CGRect
    ) {
        self.windowId = windowId
        self.pid = pid
        self.title = title
        self.appName = appName
        self.bundleId = bundleId
        self.subrole = subrole
        self.isDialog = isDialog
        self.isFixedSize = isFixedSize
        self.hasCloseButton = hasCloseButton
        self.hasFullscreenButton = hasFullscreenButton
        self.frame = frame
    }
}

extension WindowInfo: Codable {
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        windowId = try c.decode(UInt32.self, forKey: .windowId)
        pid = try c.decode(Int32.self, forKey: .pid)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId)
        subrole = try c.decodeIfPresent(String.self, forKey: .subrole)
        isDialog = try c.decode(Bool.self, forKey: .isDialog)
        isFixedSize = try c.decode(Bool.self, forKey: .isFixedSize)
        hasCloseButton = try c.decode(Bool.self, forKey: .hasCloseButton)
        hasFullscreenButton = try c.decode(Bool.self, forKey: .hasFullscreenButton)
        frame = try c.decode(FlatRect.self, forKey: .frame).cgRect
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try encodeFields(into: &c)
    }

    // A window-created event and a windows query carry the same flat fields.
    func encodeFields(into c: inout KeyedEncodingContainer<WireKey>) throws {
        try c.encode(windowId, forKey: .windowId)
        try c.encode(pid, forKey: .pid)
        try c.encode(title, forKey: .title)
        try c.encode(appName, forKey: .appName)
        try c.encode(bundleId, forKey: .bundleId)
        try c.encode(subrole, forKey: .subrole)
        try c.encode(isDialog, forKey: .isDialog)
        try c.encode(isFixedSize, forKey: .isFixedSize)
        try c.encode(hasCloseButton, forKey: .hasCloseButton)
        try c.encode(hasFullscreenButton, forKey: .hasFullscreenButton)
        try c.encode(FlatRect(frame), forKey: .frame)
    }
}

/// One attached display as the brain sees it: index and geometry as
/// before, plus its identity and the role this daemon assigned it (see
/// `ScreenRoleMap`). The brain places workspaces by role, never by side.
package struct ScreenInfo: Sendable {
    package let screenId: Int
    package let frame: CGRect
    package let uuid: String
    package let name: String
    package let role: ScreenRole

    package init(screenId: Int, frame: CGRect, uuid: String, name: String, role: ScreenRole) {
        self.screenId = screenId
        self.frame = frame
        self.uuid = uuid
        self.name = name
        self.role = role
    }
}

extension ScreenInfo: Codable {
    private enum CodingKeys: String, CodingKey {
        case screenId, frame, uuid, name, role
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenId = try c.decode(Int.self, forKey: .screenId)
        frame = try c.decode(FlatRect.self, forKey: .frame).cgRect
        uuid = try c.decodeIfPresent(String.self, forKey: .uuid) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        role = try c.decodeIfPresent(ScreenRole.self, forKey: .role) ?? .primary
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(screenId, forKey: .screenId)
        try c.encode(FlatRect(frame), forKey: .frame)
        try c.encode(uuid, forKey: .uuid)
        try c.encode(name, forKey: .name)
        try c.encode(role, forKey: .role)
    }
}

package struct WindowTarget: Decodable, Sendable {
    package let windowId: UInt32
    package let pid: Int32

    /// AX can succeed but return a null window or an invalid owner.
    package init?(observed: (windowId: UInt32, pid: Int32)?) {
        guard let observed, observed.windowId > 0, observed.pid > 0 else { return nil }
        (windowId, pid) = observed
    }

    package init(from decoder: Decoder) throws {
        (windowId, pid) = try decoder.container(keyedBy: WireKey.self).windowTarget()
    }
}

package struct FrameAssignment: Codable, Sendable {
    package let windowId: UInt32
    package let pid: Int32
    package let frame: CGRect

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        (windowId, pid) = try c.windowTarget()
        let rect = try c.decode(FlatRect.self, forKey: .frame)
        // Match Kernel.Geometry.validFrame before CGRect can normalise a negative size.
        guard rect.w >= 0, rect.h >= 0,
              rect.x.isFinite, rect.y.isFinite, rect.w.isFinite, rect.h.isFinite,
              (rect.x + rect.w).isFinite, (rect.y + rect.h).isFinite else {
            throw DecodingError.dataCorruptedError(
                forKey: .frame, in: c,
                debugDescription: "Cannot place this window. Its frame has a negative size or a non-finite coordinate or edge."
            )
        }
        frame = rect.cgRect
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.encode(windowId, forKey: .windowId)
        try c.encode(pid, forKey: .pid)
        try c.encode(FlatRect(frame), forKey: .frame)
    }
}

package struct HotkeySpec: Codable, Sendable {
    package let id: UInt32
    package let keyCode: UInt32
    package let modifiers: UInt32
}
