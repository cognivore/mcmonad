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
    @FlatRect package var frame: CGRect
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
        self._frame = FlatRect(frame)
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
        _frame = try c.decode(FlatRect.self, forKey: .frame)
        isFocused = try c.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
        isFloating = try c.decodeIfPresent(Bool.self, forKey: .isFloating) ?? false
    }
}

/// A workspace visible on a specific screen.
package struct OverlayScreenEntry: Codable, Sendable {
    package let screenId: Int
    @FlatRect package var frame: CGRect
    package let workspaceTag: String
    package let isActive: Bool
    package let windows: [OverlayWindowEntry]

    package init(screenId: Int, frame: CGRect, workspaceTag: String, isActive: Bool, windows: [OverlayWindowEntry]) {
        self.screenId = screenId
        self._frame = FlatRect(frame)
        self.workspaceTag = workspaceTag
        self.isActive = isActive
        self.windows = windows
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

    /// Use the enclosing workspace's tag, even for an entry without a tag.
    /// Preserve wire order and duplicates so consumers can detect ambiguity.
    package var occupied: [(tag: String, onScreen: Bool, windows: [OverlayWindowEntry])] {
        screens.compactMap { $0.windows.isEmpty ? nil : ($0.workspaceTag, true, $0.windows) }
            + hiddenWorkspaces.compactMap { $0.windows.isEmpty ? nil : ($0.tag, false, $0.windows) }
    }

    package typealias TaggedWindow = (window: OverlayWindowEntry, tag: String)

    package var windows: some Sequence<TaggedWindow> {
        occupied.lazy.flatMap { space in space.windows.lazy.map { (window: $0, tag: space.tag) } }
    }

    /// Features keyed by window number must skip every occurrence of an
    /// ambiguous number. Keep the screen-first order for indexing.
    package var uniqueWindows: [TaggedWindow] {
        let rows = Array(windows)
        var seen = Set<UInt32>(), repeated = Set<UInt32>()
        for (window, _) in rows where !seen.insert(window.windowId).inserted {
            repeated.insert(window.windowId)
        }
        return repeated.isEmpty ? rows : rows.filter { !repeated.contains($0.window.windowId) }
    }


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

/// Shared snapshot lookup and window/workspace navigation for desktop clients.
/// Keeps each client off the full `IPCEvent` channel.
@MainActor
package protocol DesktopActions {
    var snapshot: OverlaySnapshot? { get }
    func focus(_ id: UInt32, _ pid: Int32)
    func view(_ tag: String)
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
