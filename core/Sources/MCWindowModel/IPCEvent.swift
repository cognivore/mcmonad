import Foundation
import CoreGraphics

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
        var container = encoder.container(keyedBy: WireKey.self)
        switch self {
        case .windowCreated(let info):
            try container.encode("window-created", forKey: .event)
            try info.encodeFields(into: &container)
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
            try container.encode(windowProtocolVersion, forKey: .protocolVersion)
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
