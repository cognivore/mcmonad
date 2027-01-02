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
    case windowTitleChanged(WindowTarget, title: String?)
    case windowFrameChanged(windowId: UInt32, frame: CGRect)
    /// A SetFrames readback found the window off its wanted frame. Reported
    /// as a fact; the brain decides whether to re-send.
    case windowFrameDefied(FrameAssignment, frame: CGRect)
    case frontAppChanged(pid: Int32)
    case focusedWindowChanged(WindowTarget)
    case screensChanged(screens: [ScreenInfo])
    case hotkeyPressed(hotkeyId: Int)
    case mouseEnteredWindow(WindowTarget)
    case windowDragCompleted(WindowTarget, frame: CGRect)
    case userMouseDown
    /// A program opened a link. The brain answers with `openLink` and the
    /// same id; the link itself stays here.
    case linkOpened(id: Int, senderPids: [Int32], lastUsed: WindowTarget?, retarget: Bool)
    case workspaceRequest(id: UUID, issued: TimeInterval, senderPids: [Int32], args: [String])
    case menuToggleDebug
    case menuFocusWindow(WindowTarget)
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
        func window(_ name: String, _ target: WindowTarget) throws {
            try event(name, .windowId, target.windowId)
            try c.encode(target.pid, forKey: .pid)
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
        case .windowTitleChanged(let target, let title):
            try window("window-title-changed", target)
            try c.encode(title, forKey: .title)
        case .windowFrameChanged(let windowId, let frame):
            try event("window-frame-changed", .windowId, windowId)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .windowFrameDefied(let assignment, let frame):
            try window("window-frame-defied", assignment.target)
            try c.encode(FlatRect(assignment.frame), forKey: .want)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .frontAppChanged(let pid):
            try event("front-app-changed", .pid, pid)
        case .focusedWindowChanged(let target):
            try window("focused-window-changed", target)
        case .screensChanged(let screens):
            try event("screens-changed", .screens, screens)
        case .hotkeyPressed(let hotkeyId):
            try event("hotkey-pressed", .hotkeyId, hotkeyId)
        case .mouseEnteredWindow(let target):
            try window("mouse-entered-window", target)
        case .windowDragCompleted(let target, let frame):
            try window("window-drag-completed", target)
            try c.encode(FlatRect(frame), forKey: .frame)
        case .userMouseDown:
            try event("user-mouse-down")
        case .linkOpened(let id, let senderPids, let lastUsed, let retarget):
            try event("link-opened", .id, id)
            try c.encode(senderPids, forKey: .senderPids)
            try c.encode(retarget, forKey: .retarget)
            if let lastUsed {
                try c.encode(lastUsed.windowId, forKey: .windowId)
                try c.encode(lastUsed.pid, forKey: .pid)
            }
        case .workspaceRequest(let id, let issued, let pids, let args):
            try event("workspace-request", .id, id)
            try c.encode(issued, forKey: .issued)
            try c.encode(pids, forKey: .senderPids)
            try c.encode(args, forKey: .args)
        case .menuToggleDebug:
            try event("menu-toggle-debug")
        case .menuFocusWindow(let target):
            try window("menu-focus-window", target)
        case .menuViewWorkspace(let tag):
            try event("menu-view-workspace", .tag, tag)
        case .focusedWindowQueryReply(let id, let target):
            if let target {
                try window("focused-window-query-response", target)
                try c.encode(id.value, forKey: .id)
            } else {
                try event("focused-window-query-empty", .id, id.value)
            }
        case .ignoredAttributionQuery(let screenFrame, let windows):
            try event("ignored-attribution-query", .screenFrame, FlatRect(screenFrame))
            try c.encode(windows, forKey: .windows)
        case .timerStart(let seconds, let label):
            try timer("timer-start", seconds: seconds, label: label)
        case .timer(.snooze(let seconds, let label, let workspace)):
            try timer("timer-snooze", seconds: seconds, label: label, workspace: workspace)
        case .timer(.fired(let id)):
            try event("timer-fired", .id, id)
        case .timer(.cancel(let id)):
            try event("timer-cancel", .id, id)
        case .timer(.cancelAll):
            try event("timer-cancel-all")
        case .timer(.dismiss(let label, let workspace)):
            try timer("timer-dismiss", label: label, workspace: workspace)
        case .timer(.jump(let label, let workspace)):
            try timer("timer-jump", label: label, workspace: workspace)
        case .queryWindowsResponse(let windows):
            try response(.windows, windows)
        case .queryScreensResponse(let screens):
            try response(.screens, screens)
        case .ready:
            try event("ready", .protocolVersion, windowProtocolVersion)
        }
    }
}
