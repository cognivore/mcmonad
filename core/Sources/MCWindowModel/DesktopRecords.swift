import Foundation
import CoreGraphics

// MARK: - TimerSpec (one running countdown; Haskell -> Swift)

/// One countdown timer in a `set-timers` command. The Haskell brain owns
/// timer state and is authoritative; the daemon renders the menubar
/// countdown from this and fires the reminder when `fireAt` passes.
/// `fireAt` is absolute POSIX epoch seconds (UTC) — directly comparable to
/// `Date().timeIntervalSince1970`. `workspace` is the tag the timer was
/// started from, used by the reminder's "Jump to workspace" button.
package struct TimerSpec: Codable, Sendable {
    package let id: Int
    package let label: String
    package let fireAt: Double
    package let workspace: String
    /// The interval that fired, for Peek. Absent on timers saved before Peek.
    package let durationSec: Double?
}

// MARK: - Overlay/Menu snapshot (Haskell -> Swift)

/// One window's entry in the workspace tree + debug overlay snapshot.
/// `frame` is the intended frame in wire coordinates (top-left origin,
/// same convention as 'WindowInfo.frame' and 'FrameAssignment.frame').
package struct OverlayWindowEntry: Codable, Sendable {
    package let windowId: UInt32
    package let pid: Int32
    package let appName: String?
    package let title: String?
    package let bundleId: String?
    package let workspaceTag: String?
    package let frame: CGRect
    package let isFocused: Bool
    package let isFloating: Bool

    private enum CodingKeys: String, CodingKey {
        case windowId, pid, appName, title, bundleId, workspaceTag
        case frame, isFocused, isFloating
    }

    package init(
        windowId: UInt32, pid: Int32,
        appName: String?, title: String?, bundleId: String?,
        workspaceTag: String?, frame: CGRect,
        isFocused: Bool, isFloating: Bool
    ) {
        self.windowId = windowId
        self.pid = pid
        self.appName = appName
        self.title = title
        self.bundleId = bundleId
        self.workspaceTag = workspaceTag
        self.frame = frame
        self.isFocused = isFocused
        self.isFloating = isFloating
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowId = try c.decode(UInt32.self, forKey: .windowId)
        pid = try c.decode(Int32.self, forKey: .pid)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId)
        workspaceTag = try c.decodeIfPresent(String.self, forKey: .workspaceTag)
        frame = try c.decode(FlatRect.self, forKey: .frame).cgRect
        isFocused = try c.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
        isFloating = try c.decodeIfPresent(Bool.self, forKey: .isFloating) ?? false
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(windowId, forKey: .windowId)
        try c.encode(pid, forKey: .pid)
        try c.encodeIfPresent(appName, forKey: .appName)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(bundleId, forKey: .bundleId)
        try c.encodeIfPresent(workspaceTag, forKey: .workspaceTag)
        try c.encode(FlatRect(frame), forKey: .frame)
        try c.encode(isFocused, forKey: .isFocused)
        try c.encode(isFloating, forKey: .isFloating)
    }
}

/// A workspace visible on a specific screen.
package struct OverlayScreenEntry: Codable, Sendable {
    package let screenId: Int
    package let frame: CGRect
    package let workspaceTag: String
    package let isActive: Bool
    package let windows: [OverlayWindowEntry]

    private enum CodingKeys: String, CodingKey {
        case screenId, frame, workspaceTag, isActive, windows
    }

    package init(screenId: Int, frame: CGRect, workspaceTag: String, isActive: Bool, windows: [OverlayWindowEntry]) {
        self.screenId = screenId
        self.frame = frame
        self.workspaceTag = workspaceTag
        self.isActive = isActive
        self.windows = windows
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenId = try c.decode(Int.self, forKey: .screenId)
        frame = try c.decode(FlatRect.self, forKey: .frame).cgRect
        workspaceTag = try c.decode(String.self, forKey: .workspaceTag)
        isActive = try c.decode(Bool.self, forKey: .isActive)
        windows = try c.decode([OverlayWindowEntry].self, forKey: .windows)
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(screenId, forKey: .screenId)
        try c.encode(FlatRect(frame), forKey: .frame)
        try c.encode(workspaceTag, forKey: .workspaceTag)
        try c.encode(isActive, forKey: .isActive)
        try c.encode(windows, forKey: .windows)
    }
}

/// A workspace not displayed on any screen.
package struct OverlayHiddenWorkspace: Codable, Sendable {
    package let tag: String
    package let windows: [OverlayWindowEntry]
}

/// A window the manage hook explicitly ignored (doIgnore). mcmonad never
/// positions or hides these, so there's no frame or workspace tag here —
/// just identity. See `QueryServer` for how a screen is attributed.
package struct OverlayIgnoredWindow: Codable, Sendable {
    package let windowId: UInt32
    package let pid: Int32
}

/// Snapshot of mcmonad's WindowSet, pushed from Haskell on every windows
/// call. Drives both the menubar workspace tree and the debug overlay.
package struct OverlaySnapshot: Codable, Sendable {
    package let debugOverlays: Bool
    package let screens: [OverlayScreenEntry]
    package let hiddenWorkspaces: [OverlayHiddenWorkspace]
    /// Required even when empty. A default would silently drop ignored windows from queries.
    package let ignoredWindows: [OverlayIgnoredWindow]

    package init(
        debugOverlays: Bool, screens: [OverlayScreenEntry],
        hiddenWorkspaces: [OverlayHiddenWorkspace], ignoredWindows: [OverlayIgnoredWindow]
    ) {
        self.debugOverlays = debugOverlays
        self.screens = screens
        self.hiddenWorkspaces = hiddenWorkspaces
        self.ignoredWindows = ignoredWindows
    }
}

// MARK: - Ignored-window attribution (Swift -> Haskell -> Swift)

/// One ignored window's identity and live AX frame, sent to the brain so it
/// can attribute the window to a screen. Swift reports the frame as a fact.
package struct IgnoredAttributionFact: Encodable, Sendable {
    package let windowId: UInt32
    package let pid: Int32
    package let frame: FlatRect

    package init(windowId: UInt32, pid: Int32, frame: FlatRect) {
        self.windowId = windowId
        self.pid = pid
        self.frame = frame
    }
}
