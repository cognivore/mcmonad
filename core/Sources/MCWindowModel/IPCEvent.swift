import Foundation
import CoreGraphics

// MARK: - Events (Swift -> Haskell)

/// Events emitted by the timer widget back to the brain.
package enum TimerEvent: Equatable, Sendable {
    case fired(id: Int)
    case cancel(id: Int)
    case cancelAll
    case snooze(seconds: Double, label: String, workspace: String)
    case jump(label: String, workspace: String)
    case dismiss(label: String, workspace: String)
}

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
    /// Each query gets one answer with the caller's ID, even when AX
    /// couldn't resolve a target. Unsolicited focus changes carry no ID.
    case focusedWindowQueryReply(id: FocusQueryID, target: WindowTarget?)
    /// Ask the brain which ignored windows belong to `screenFrame`. Answered
    /// by an `IPCCommand.ignoredAttributionReply` echoing that frame.
    case ignoredAttributionQuery(screenFrame: CGRect, windows: [IgnoredAttributionFact])
    case timerStart(seconds: Double, label: String)
    case timer(TimerEvent)
    case queryWindowsResponse(windows: [WindowInfo])
    case queryScreensResponse(screens: [ScreenInfo])
    case ready

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        func event(_ name: String) throws {
            try c.encode(name, forKey: .event)
        }
        func event<T: Encodable>(_ name: String, _ key: WireKey, _ value: T) throws {
            try event(name)
            try c.encode(value, forKey: key)
        }
        func response<T: Encodable>(_ key: WireKey, _ entries: [T]) throws {
            try c.encode(key.rawValue, forKey: .response)
            try c.encode(entries, forKey: key)
        }
        func window(_ name: String, _ windowId: UInt32, _ pid: Int32) throws {
            try event(name)
            try c.encode(windowId, forKey: .windowId)
            try c.encode(pid, forKey: .pid)
        }
        func timer(_ name: String, seconds: Double? = nil, label: String, workspace: String? = nil) throws {
            try event(name)
            try c.encodeIfPresent(seconds, forKey: .seconds)
            try c.encode(label, forKey: .label)
            try c.encodeIfPresent(workspace, forKey: .workspace)
        }

        switch self {
        case .windowCreated(let info):
            try event("window-created")
            try info.encodeFields(into: &c)
        case .windowDestroyed(let windowId):
            try event("window-destroyed", .windowId, windowId)
        case .windowTitleChanged(let windowId, let pid, let title):
            try window("window-title-changed", windowId, pid)
            try c.encode(title, forKey: .title)
        case .windowFrameChanged(let windowId, let frame):
            try event("window-frame-changed")
            try c.encode(windowId, forKey: .windowId)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .windowFrameDefied(let windowId, let pid, let want, let frame):
            try window("window-frame-defied", windowId, pid)
            try c.encode(FlatRect(want), forKey: .want)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .frontAppChanged(let pid):
            try event("front-app-changed", .pid, pid)
        case .focusedWindowChanged(let windowId, let pid):
            try window("focused-window-changed", windowId, pid)
        case .screensChanged(let screens):
            try event("screens-changed", .screens, screens)
        case .hotkeyPressed(let hotkeyId):
            try event("hotkey-pressed", .hotkeyId, hotkeyId)
        case .mouseEnteredWindow(let windowId, let pid):
            try window("mouse-entered-window", windowId, pid)
        case .windowDragCompleted(let windowId, let pid, let frame):
            try window("window-drag-completed", windowId, pid)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .userMouseDown:
            try event("user-mouse-down")
        case .linkOpened(let id, let senderPids, let lastUsed, let retarget):
            try event("link-opened")
            try c.encode(id, forKey: .id)
            try c.encode(senderPids, forKey: .senderPids)
            try c.encode(retarget, forKey: .retarget)
            if let lastUsed {
                try c.encode(lastUsed.windowId, forKey: .windowId)
                try c.encode(lastUsed.pid, forKey: .pid)
            }
        case .workspaceRequest(let id, let issued, let pids, let args):
            try event("workspace-request")
            try c.encode(id, forKey: .id)
            try c.encode(issued, forKey: .issued)
            try c.encode(pids, forKey: .senderPids)
            try c.encode(args, forKey: .args)
        case .menuToggleDebug:
            try event("menu-toggle-debug")
        case .menuFocusWindow(let windowId, let pid):
            try window("menu-focus-window", windowId, pid)
        case .menuViewWorkspace(let tag):
            try event("menu-view-workspace", .tag, tag)
        case .focusedWindowQueryReply(let id, let target):
            if let target {
                try window("focused-window-query-response", target.windowId, target.pid)
                try c.encode(id.value, forKey: .id)
            } else {
                try event("focused-window-query-empty", .id, id.value)
            }
        case .ignoredAttributionQuery(let screenFrame, let windows):
            try event("ignored-attribution-query")
            try c.encode(FlatRect(screenFrame), forKey: .screenFrame)
            try c.encode(windows, forKey: .windows)
        case .timerStart(let seconds, let label):
            try timer("timer-start", seconds: seconds, label: label)
        case .timer(let timerEvent):
            switch timerEvent {
            case .snooze(let seconds, let label, let workspace):
                try timer("timer-snooze", seconds: seconds, label: label, workspace: workspace)
            case .fired(let id):
                try event("timer-fired", .id, id)
            case .cancel(let id):
                try event("timer-cancel", .id, id)
            case .cancelAll:
                try event("timer-cancel-all")
            case .dismiss(let label, let workspace):
                try timer("timer-dismiss", label: label, workspace: workspace)
            case .jump(let label, let workspace):
                try timer("timer-jump", label: label, workspace: workspace)
            }
        case .queryWindowsResponse(let windows):
            try response(.windows, windows)
        case .queryScreensResponse(let screens):
            try response(.screens, screens)
        case .ready:
            try event("ready", .protocolVersion, windowProtocolVersion)
        }
    }
}
