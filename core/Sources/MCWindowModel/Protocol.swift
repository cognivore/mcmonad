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
    private enum CodingKeys: String, CodingKey {
        case windowId, pid, title, appName, bundleId, subrole
        case isDialog, isFixedSize, hasCloseButton, hasFullscreenButton, frame
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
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
        var c = encoder.container(keyedBy: CodingKeys.self)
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

// MARK: - Shared IPC Types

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

package struct FrameAssignment: Sendable {
    package let windowId: UInt32
    package let pid: Int32
    package let frame: CGRect
}

extension FrameAssignment: Codable {
    private enum CodingKeys: String, CodingKey {
        case windowId, pid, frame
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowId = try c.decode(UInt32.self, forKey: .windowId)
        pid = try c.decode(Int32.self, forKey: .pid)
        frame = try c.decode(FlatRect.self, forKey: .frame).cgRect
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(windowId, forKey: .windowId)
        try c.encode(pid, forKey: .pid)
        try c.encode(FlatRect(frame), forKey: .frame)
    }
}

package struct HotkeySpec: Codable, Sendable {
    package let id: Int
    package let keyCode: UInt32
    package let modifiers: UInt32
}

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
        self.windowId = windowId; self.pid = pid
        self.appName = appName; self.title = title; self.bundleId = bundleId
        self.workspaceTag = workspaceTag; self.frame = frame
        self.isFocused = isFocused; self.isFloating = isFloating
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
        self.screenId = screenId; self.frame = frame
        self.workspaceTag = workspaceTag; self.isActive = isActive; self.windows = windows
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
    package let ignoredWindows: [OverlayIgnoredWindow]

    private enum CodingKeys: String, CodingKey {
        case debugOverlays, screens, hiddenWorkspaces, ignoredWindows
    }

    package init(debugOverlays: Bool, screens: [OverlayScreenEntry],
         hiddenWorkspaces: [OverlayHiddenWorkspace],
         ignoredWindows: [OverlayIgnoredWindow]) {
        self.debugOverlays = debugOverlays; self.screens = screens
        self.hiddenWorkspaces = hiddenWorkspaces; self.ignoredWindows = ignoredWindows
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        debugOverlays = try c.decode(Bool.self, forKey: .debugOverlays)
        screens = try c.decode([OverlayScreenEntry].self, forKey: .screens)
        hiddenWorkspaces = try c.decode([OverlayHiddenWorkspace].self, forKey: .hiddenWorkspaces)
        // Required, like every other field: the protocol version already
        // guarantees the brain sends it, and inventing an empty list for
        // one that does not would hide ignored windows from the query
        // socket without a trace.
        ignoredWindows = try c.decode([OverlayIgnoredWindow].self, forKey: .ignoredWindows)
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

// MARK: - Events (Swift -> Haskell)

package enum IPCEvent: Encodable, Sendable {
    case windowCreated(WindowInfo)
    case windowDestroyed(windowId: UInt32)
    case windowTitleChanged(windowId: UInt32, pid: Int32, title: String?)
    case windowFrameChanged(windowId: UInt32, frame: CGRect)
    /// A SetFrames readback found the window off its wanted frame. Reported
    /// as a fact; the brain decides whether to re-send.
    case windowFrameDefied(windowId: UInt32, pid: Int32, want: CGRect, frame: CGRect)
    case frontAppChanged(pid: Int32)
    case focusedWindowChanged(windowId: UInt32, pid: Int32)
    case screensChanged(screens: [ScreenInfo])
    case hotkeyPressed(hotkeyId: Int)
    case mouseEnteredWindow(windowId: UInt32, pid: Int32)
    case windowDragCompleted(windowId: UInt32, pid: Int32, frame: CGRect)
    case userMouseDown
    /// A program opened a link. The brain answers with `openLink` and the
    /// same id; the link itself stays here.
    case linkOpened(id: Int, senderPids: [Int32], lastUsed: (windowId: UInt32, pid: Int32)?, retarget: Bool)
    case workspaceRequest(id: UUID, issued: TimeInterval, senderPids: [Int32], args: [String])
    case menuToggleDebug
    case menuFocusWindow(windowId: UInt32, pid: Int32)
    case menuViewWorkspace(tag: String)
    case focusedWindowQueryResponse(windowId: UInt32, pid: Int32)
    /// The answer to `query-focused-window` when macOS has no focused
    /// window. Every query is answered exactly once, with this or with
    /// `focusedWindowQueryResponse`, so the brain can pair answers with
    /// the callers that asked.
    case focusedWindowQueryEmpty
    /// Ask the brain which ignored windows belong to `screenFrame`. Answered
    /// by an `IPCCommand.ignoredAttributionReply` echoing that frame.
    case ignoredAttributionQuery(screenFrame: CGRect, windows: [IgnoredAttributionFact])
    case timerStart(seconds: Double, label: String)
    case timerSnooze(seconds: Double, label: String, workspace: String)
    case timerFired(id: Int)
    case timerCancel(id: Int)
    case timerCancelAll
    case timerDismiss(label: String, workspace: String)
    case timerJump(label: String, workspace: String)
    case ready

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        switch self {
        case .windowCreated(let info):
            try container.encode("window-created", forKey: .event)
            try container.encode(info.windowId, forKey: .windowId)
            try container.encode(info.pid, forKey: .pid)
            try container.encode(info.title, forKey: .title)
            try container.encode(info.appName, forKey: .appName)
            try container.encode(info.bundleId, forKey: .bundleId)
            try container.encode(info.subrole, forKey: .subrole)
            try container.encode(info.isDialog, forKey: .isDialog)
            try container.encode(info.isFixedSize, forKey: .isFixedSize)
            try container.encode(info.hasCloseButton, forKey: .hasCloseButton)
            try container.encode(info.hasFullscreenButton, forKey: .hasFullscreenButton)
            try container.encode(FlatRect(info.frame), forKey: .frame)
        case .windowDestroyed(let windowId):
            try container.encode("window-destroyed", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
        case .windowTitleChanged(let windowId, let pid, let title):
            try container.encode("window-title-changed", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
            try container.encode(title, forKey: .title)
        case .windowFrameChanged(let windowId, let frame):
            try container.encode("window-frame-changed", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(FlatRect(frame), forKey: .frame)
        case .windowFrameDefied(let windowId, let pid, let want, let frame):
            try container.encode("window-frame-defied", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
            try container.encode(FlatRect(want), forKey: .want)
            try container.encode(FlatRect(frame), forKey: .frame)
        case .frontAppChanged(let pid):
            try container.encode("front-app-changed", forKey: .event)
            try container.encode(pid, forKey: .pid)
        case .focusedWindowChanged(let windowId, let pid):
            try container.encode("focused-window-changed", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
        case .screensChanged(let screens):
            try container.encode("screens-changed", forKey: .event)
            try container.encode(screens, forKey: .screens)
        case .hotkeyPressed(let hotkeyId):
            try container.encode("hotkey-pressed", forKey: .event)
            try container.encode(hotkeyId, forKey: .hotkeyId)
        case .mouseEnteredWindow(let windowId, let pid):
            try container.encode("mouse-entered-window", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
        case .windowDragCompleted(let windowId, let pid, let frame):
            try container.encode("window-drag-completed", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
            try container.encode(FlatRect(frame), forKey: .frame)
        case .userMouseDown:
            try container.encode("user-mouse-down", forKey: .event)
        case .linkOpened(let id, let senderPids, let lastUsed, let retarget):
            try container.encode("link-opened", forKey: .event)
            try container.encode(id, forKey: .id)
            try container.encode(senderPids, forKey: .senderPids)
            try container.encode(retarget, forKey: .retarget)
            if let lastUsed {
                try container.encode(lastUsed.windowId, forKey: .windowId)
                try container.encode(lastUsed.pid, forKey: .pid)
            }
        case .workspaceRequest(let id, let issued, let pids, let args):
            try container.encode("workspace-request", forKey: .event)
            try container.encode(id, forKey: .id)
            try container.encode(issued, forKey: .issued)
            try container.encode(pids, forKey: .senderPids)
            try container.encode(args, forKey: .args)
        case .menuToggleDebug:
            try container.encode("menu-toggle-debug", forKey: .event)
        case .menuFocusWindow(let windowId, let pid):
            try container.encode("menu-focus-window", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
        case .menuViewWorkspace(let tag):
            try container.encode("menu-view-workspace", forKey: .event)
            try container.encode(tag, forKey: .tag)
        case .focusedWindowQueryEmpty:
            try container.encode("focused-window-query-empty", forKey: .event)
        case .focusedWindowQueryResponse(let windowId, let pid):
            try container.encode("focused-window-query-response", forKey: .event)
            try container.encode(windowId, forKey: .windowId)
            try container.encode(pid, forKey: .pid)
        case .ignoredAttributionQuery(let screenFrame, let windows):
            try container.encode("ignored-attribution-query", forKey: .event)
            try container.encode(FlatRect(screenFrame), forKey: .screenFrame)
            try container.encode(windows, forKey: .windows)
        case .timerStart(let seconds, let label):
            try container.encode("timer-start", forKey: .event)
            try container.encode(seconds, forKey: .seconds)
            try container.encode(label, forKey: .label)
        case .timerSnooze(let seconds, let label, let workspace):
            try container.encode("timer-snooze", forKey: .event)
            try container.encode(seconds, forKey: .seconds)
            try container.encode(label, forKey: .label)
            try container.encode(workspace, forKey: .workspace)
        case .timerFired(let id):
            try container.encode("timer-fired", forKey: .event)
            try container.encode(id, forKey: .id)
        case .timerCancel(let id):
            try container.encode("timer-cancel", forKey: .event)
            try container.encode(id, forKey: .id)
        case .timerCancelAll:
            try container.encode("timer-cancel-all", forKey: .event)
        case .timerDismiss(let label, let workspace):
            try container.encode("timer-dismiss", forKey: .event)
            try container.encode(label, forKey: .label)
            try container.encode(workspace, forKey: .workspace)
        case .timerJump(let label, let workspace):
            try container.encode("timer-jump", forKey: .event)
            try container.encode(label, forKey: .label)
            try container.encode(workspace, forKey: .workspace)
        case .ready:
            try container.encode("ready", forKey: .event)
        }
    }
}

// MARK: - Commands (Haskell -> Swift)

/// Commands understood by the optional desktop. The minimal server can
/// read the same stream without loading any of the feature libraries.
package enum DesktopCommand: Sendable {
    case setWorkspaceIndicator(tag: String)
    case setDebugOverlays(on: Bool)
    case setOverlayState(snapshot: OverlaySnapshot)
    case showSpotlight(mode: String)
    case setTimers(timers: [TimerSpec])
    /// Turn the in-memory OCR index of displayed windows on or off
    /// (`MCMonad.Config.ocrIndex`). Recognised text never crosses this socket;
    /// separately authorised Claude features may send excerpts to the provider.
    case setOcrIndex(on: Bool)
    /// The browsers links are routed to (`MCMonad.Config.linkBrowsers`), by
    /// bundle identifier, preferred first; none when they are not.
    case setLinkBrowsers(bundleIds: [String])
    /// The brain's answer to `linkOpened`: the window to open it in, whether
    /// to leave the user's view alone, and the workspaces to name if so.
    case openLink(id: Int, window: (windowId: UInt32, pid: Int32)?, quiet: Bool, from: String?, workspace: String?)
    case workspaceReply(id: UUID, reply: String, from: String?, workspace: String?)
    /// The brain's answer to an `ignoredAttributionQuery`: the ignored windows
    /// whose home screen is the one nearest `screenFrame`.
    case ignoredAttributionReply(screenFrame: CGRect, windowIds: [UInt32])
}

package enum IPCCommand: Decodable, Sendable {
    case setFrames(frames: [FrameAssignment])
    case focusWindow(windowId: UInt32, pid: Int32)
    /// The user asked to see this window or, with none, an empty workspace:
    /// go to the macOS Space that shows it.
    case reveal(window: (windowId: UInt32, pid: Int32)?)
    case hideWindows(windowIds: [UInt32])
    case showWindows(windowIds: [UInt32])
    case queryWindows
    case queryScreens
    case registerHotkeys(hotkeys: [HotkeySpec])
    case closeWindow(windowId: UInt32, pid: Int32)
    case warpMouse(x: Double, y: Double)
    case queryFocusedWindow
    case desktop(DesktopCommand)

    private enum CmdType: String, Decodable {
        case setFrames = "set-frames"
        case focusWindow = "focus-window"
        case reveal
        case hideWindows = "hide-windows"
        case showWindows = "show-windows"
        case queryWindows = "query-windows"
        case queryScreens = "query-screens"
        case registerHotkeys = "register-hotkeys"
        case closeWindow = "close-window"
        case setWorkspaceIndicator = "set-workspace-indicator"
        case warpMouse = "warp-mouse"
        case setDebugOverlays = "set-debug-overlays"
        case setOverlayState = "set-overlay-state"
        case queryFocusedWindow = "query-focused-window"
        case showWindowPicker = "show-window-picker"
        case showSpotlight = "show-spotlight"
        case setTimers = "set-timers"
        case setOcrIndex = "set-ocr-index"
        case setLinkBrowsers = "set-link-browsers"
        case openLink = "open-link"
        case workspaceReply = "workspace-reply"
        case ignoredAttributionReply = "ignored-attribution-reply"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        let cmd = try container.decode(CmdType.self, forKey: .cmd)
        switch cmd {
        case .setFrames:
            let frames = try container.decode([FrameAssignment].self, forKey: .frames)
            self = .setFrames(frames: frames)
        case .focusWindow:
            let windowId = try container.decode(UInt32.self, forKey: .windowId)
            let pid = try container.decode(Int32.self, forKey: .pid)
            self = .focusWindow(windowId: windowId, pid: pid)
        case .reveal:
            if let windowId = try container.decodeIfPresent(UInt32.self, forKey: .windowId) {
                self = .reveal(window: (windowId, try container.decode(Int32.self, forKey: .pid)))
            } else {
                self = .reveal(window: nil)
            }
        case .hideWindows:
            let windowIds = try container.decode([UInt32].self, forKey: .windowIds)
            self = .hideWindows(windowIds: windowIds)
        case .showWindows:
            let windowIds = try container.decode([UInt32].self, forKey: .windowIds)
            self = .showWindows(windowIds: windowIds)
        case .queryWindows:
            self = .queryWindows
        case .queryScreens:
            self = .queryScreens
        case .registerHotkeys:
            let hotkeys = try container.decode([HotkeySpec].self, forKey: .hotkeys)
            self = .registerHotkeys(hotkeys: hotkeys)
        case .closeWindow:
            let windowId = try container.decode(UInt32.self, forKey: .windowId)
            let pid = try container.decode(Int32.self, forKey: .pid)
            self = .closeWindow(windowId: windowId, pid: pid)
        case .setWorkspaceIndicator:
            let tag = try container.decode(String.self, forKey: .tag)
            self = .desktop(.setWorkspaceIndicator(tag: tag))
        case .warpMouse:
            let x = try container.decode(Double.self, forKey: .x)
            let y = try container.decode(Double.self, forKey: .y)
            self = .warpMouse(x: x, y: y)
        case .setDebugOverlays:
            let on = try container.decode(Bool.self, forKey: .on)
            self = .desktop(.setDebugOverlays(on: on))
        case .setOverlayState:
            let snap = try container.decode(OverlaySnapshot.self, forKey: .snapshot)
            self = .desktop(.setOverlayState(snapshot: snap))
        case .queryFocusedWindow:
            self = .queryFocusedWindow
        case .showWindowPicker:
            self = .desktop(.showSpotlight(mode: "window"))
        case .showSpotlight:
            let mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "command"
            self = .desktop(.showSpotlight(mode: mode))
        case .setTimers:
            let timers = try container.decode([TimerSpec].self, forKey: .timers)
            self = .desktop(.setTimers(timers: timers))
        case .setOcrIndex:
            let on = try container.decode(Bool.self, forKey: .on)
            self = .desktop(.setOcrIndex(on: on))
        case .setLinkBrowsers:
            self = .desktop(.setLinkBrowsers(bundleIds: try container.decode([String].self, forKey: .bundleIds)))
        case .openLink:
            let window: (UInt32, Int32)? = try container.decodeIfPresent(UInt32.self, forKey: .windowId).map {
                ($0, try container.decode(Int32.self, forKey: .pid))
            }
            self = .desktop(.openLink(
                id: try container.decode(Int.self, forKey: .id), window: window,
                quiet: try container.decode(Bool.self, forKey: .quiet),
                from: try container.decodeIfPresent(String.self, forKey: .from),
                workspace: try container.decodeIfPresent(String.self, forKey: .workspace)
            ))
        case .workspaceReply:
            self = .desktop(.workspaceReply(
                id: try container.decode(UUID.self, forKey: .id),
                reply: try container.decode(String.self, forKey: .reply),
                from: try container.decodeIfPresent(String.self, forKey: .from),
                workspace: try container.decodeIfPresent(String.self, forKey: .workspace)
            ))
        case .ignoredAttributionReply:
            let frame = try container.decode(FlatRect.self, forKey: .screenFrame).cgRect
            let windowIds = try container.decode([UInt32].self, forKey: .windowIds)
            self = .desktop(.ignoredAttributionReply(screenFrame: frame, windowIds: windowIds))
        }
    }
}

// MARK: - Query Responses

package struct QueryWindowsResponse: Encodable, Sendable {
    package let response: String = "windows"
    package let windows: [WindowInfo]
    package init(windows: [WindowInfo]) { self.windows = windows }
}

package struct QueryScreensResponse: Encodable, Sendable {
    package let response: String = "screens"
    package let screens: [ScreenInfo]
    package init(screens: [ScreenInfo]) { self.screens = screens }
}

// MARK: - Dynamic Coding Key

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }

    static let event = DynamicCodingKey(stringValue: "event")!
    static let cmd = DynamicCodingKey(stringValue: "cmd")!
    static let windowId = DynamicCodingKey(stringValue: "windowId")!
    static let windowIds = DynamicCodingKey(stringValue: "windowIds")!
    static let pid = DynamicCodingKey(stringValue: "pid")!
    static let want = DynamicCodingKey(stringValue: "want")!
    static let title = DynamicCodingKey(stringValue: "title")!
    static let appName = DynamicCodingKey(stringValue: "appName")!
    static let bundleId = DynamicCodingKey(stringValue: "bundleId")!
    static let subrole = DynamicCodingKey(stringValue: "subrole")!
    static let isDialog = DynamicCodingKey(stringValue: "isDialog")!
    static let isFixedSize = DynamicCodingKey(stringValue: "isFixedSize")!
    static let hasCloseButton = DynamicCodingKey(stringValue: "hasCloseButton")!
    static let hasFullscreenButton = DynamicCodingKey(stringValue: "hasFullscreenButton")!
    static let frame = DynamicCodingKey(stringValue: "frame")!
    static let frames = DynamicCodingKey(stringValue: "frames")!
    static let screens = DynamicCodingKey(stringValue: "screens")!
    static let hotkeyId = DynamicCodingKey(stringValue: "hotkeyId")!
    static let hotkeys = DynamicCodingKey(stringValue: "hotkeys")!
    static let tag = DynamicCodingKey(stringValue: "tag")!
    static let x = DynamicCodingKey(stringValue: "x")!
    static let y = DynamicCodingKey(stringValue: "y")!
    static let on = DynamicCodingKey(stringValue: "on")!
    static let snapshot = DynamicCodingKey(stringValue: "snapshot")!
    static let mode = DynamicCodingKey(stringValue: "mode")!
    static let seconds = DynamicCodingKey(stringValue: "seconds")!
    static let label = DynamicCodingKey(stringValue: "label")!
    static let workspace = DynamicCodingKey(stringValue: "workspace")!
    static let id = DynamicCodingKey(stringValue: "id")!
    static let timers = DynamicCodingKey(stringValue: "timers")!
    static let screenFrame = DynamicCodingKey(stringValue: "screenFrame")!
    static let windows = DynamicCodingKey(stringValue: "windows")!
    static let bundleIds = DynamicCodingKey(stringValue: "bundleIds")!
    static let senderPids = DynamicCodingKey(stringValue: "senderPids")!
    static let issued = DynamicCodingKey(stringValue: "issued")!
    static let args = DynamicCodingKey(stringValue: "args")!
    static let reply = DynamicCodingKey(stringValue: "reply")!
    static let retarget = DynamicCodingKey(stringValue: "retarget")!
    static let quiet = DynamicCodingKey(stringValue: "quiet")!
    static let from = DynamicCodingKey(stringValue: "from")!
}
