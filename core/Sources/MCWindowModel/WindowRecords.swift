import Foundation
import CoreGraphics

// MARK: - FlatRect: CGRect wire format as {"x":0,"y":0,"w":800,"h":600}

/// Immutable Codable wrapper for CGRect that serializes as flat {x,y,w,h}
/// instead of the system's nested {origin:{x,y},size:{width,height}} format.
@propertyWrapper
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

    package init(wrappedValue: CGRect) {
        self.init(wrappedValue)
    }

    package var wrappedValue: CGRect { cgRect }

    package var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - WindowInfo

package struct WindowInfo: Codable, Sendable {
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
    @FlatRect package var frame: CGRect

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
        self._frame = FlatRect(frame)
    }

    // Explicit encode preserves JSON nulls for absent optional strings on the wire.
    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try encodeFields(into: &c)
    }

    // Shared by full queries and the top-level window-created event.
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
        try c.encode(_frame, forKey: .frame)
    }
}

/// One attached display as the brain sees it: index and geometry as
/// before, plus its identity and the role this daemon assigned it (see
/// `ScreenRoleMap`). The brain places workspaces by role, never by side.
package struct ScreenInfo: Codable, Sendable {
    package let screenId: Int
    @FlatRect package var frame: CGRect
    package let uuid: String
    package let name: String
    package let role: ScreenRole

    package init(screenId: Int, frame: CGRect, uuid: String, name: String, role: ScreenRole) {
        self.screenId = screenId
        self._frame = FlatRect(frame)
        self.uuid = uuid
        self.name = name
        self.role = role
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenId = try c.decode(Int.self, forKey: .screenId)
        _frame = try c.decode(FlatRect.self, forKey: .frame)
        uuid = try c.decodeIfPresent(String.self, forKey: .uuid) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        role = try c.decodeIfPresent(ScreenRole.self, forKey: .role) ?? .primary
    }
}

/// A complete window address from a command or a native observation.
/// This establishes two positive numbers, not continued ownership.
package struct WindowTarget: Decodable, Hashable, Sendable {
    package let windowId: UInt32
    package let pid: Int32

    /// AX can succeed but return a null window or an invalid owner.
    package init?(observed: (windowId: UInt32, pid: Int32)?) {
        guard let observed, observed.windowId > 0, observed.pid > 0 else { return nil }
        (windowId, pid) = observed
    }

    package init(from decoder: Decoder) throws {
        self = try decoder.container(keyedBy: WireKey.self).windowTarget()
    }
}

package struct FrameAssignment: Codable, Sendable {
    package struct Delta: Sendable {
        // Signed offsets. CGRect would normalise a negative width or height.
        private let x, y, w, h: CGFloat

        package init(from expected: CGRect, to actual: CGRect) {
            x = actual.origin.x - expected.origin.x
            y = actual.origin.y - expected.origin.y
            w = actual.width - expected.width
            h = actual.height - expected.height
        }

        /// Match the brain's per-component tolerance in repairStep.
        package var matches: Bool { abs(x) < 1.5 && abs(y) < 1.5 && abs(w) < 1.5 && abs(h) < 1.5 }
        package var compactDescription: String { CGRect.formatQuad(x, y, w, h) }
    }

    package let target: WindowTarget
    package var windowId: UInt32 { target.windowId }
    package var pid: Int32 { target.pid }
    @FlatRect package var frame: CGRect

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.encode(windowId, forKey: .windowId)
        try c.encode(pid, forKey: .pid)
        try c.encode(_frame, forKey: .frame)
    }

    package func delta(_ actual: CGRect) -> Delta { Delta(from: frame, to: actual) }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        target = try c.windowTarget()
        let rect = try c.decode(FlatRect.self, forKey: .frame)
        // Match Kernel.Geometry.validFrame before CGRect can normalise a negative size.
        guard rect.cgRect.hasOrderedFiniteEdges else {
            throw DecodingError.dataCorruptedError(
                forKey: .frame, in: c,
                debugDescription: "Cannot place this window. Its frame has a negative size or a non-finite coordinate or edge."
            )
        }
        _frame = rect
    }
}

extension CGRect {
    // A snapshot or layout may contain a zero extent. CGRect.width
    // normalizes reversed edges, so test the stored size instead.
    package var hasOrderedFiniteEdges: Bool {
        size.width >= 0 && size.height >= 0 && origin.x.isFinite && origin.y.isFinite
            && (origin.x + size.width).isFinite && (origin.y + size.height).isFinite
    }

    package var center: CGPoint { CGPoint(x: midX, y: midY) }

    package func centerDistance(to point: CGPoint) -> CGFloat {
        hypot(midX - point.x, midY - point.y)
    }

    package func centerDistance(to other: CGRect) -> CGFloat {
        centerDistance(to: other.center)
    }

    package func overlapArea(with other: CGRect) -> CGFloat {
        let overlap = intersection(other)
        return overlap.isEmpty ? 0 : overlap.width * overlap.height
    }

    /// Return the first display with the greatest positive overlap.
    /// Callers choose their own fallback when the window is off screen.
    package func dominantDisplay<T>(in displays: [T], bounds: (T) -> CGRect) -> T? {
        var best: (display: T, area: CGFloat)?
        for display in displays {
            let area = overlapArea(with: bounds(display))
            if area > (best?.area ?? 0) { best = (display, area) }
        }
        return best?.display
    }

    fileprivate static func formatCoordinate(_ value: CGFloat) -> String {
        // Trim trailing zeros so "1146.0" → "1146", keeping "705.5" intact.
        let s = String(format: "%.1f", Double(value))
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }

    fileprivate static func formatQuad(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> String {
        "(\(formatCoordinate(x)),\(formatCoordinate(y)),\(formatCoordinate(w)),\(formatCoordinate(h)))"
    }

    package var compactDescription: String {
        Self.formatQuad(origin.x, origin.y, width, height)
    }
}

extension CGPoint {
    package var compactDescription: String {
        "(\(CGRect.formatCoordinate(x)),\(CGRect.formatCoordinate(y)))"
    }
}

package struct HotkeySpec: Codable, Sendable {
    package let id: UInt32
    package let keyCode: UInt32
    package let modifiers: UInt32
}
