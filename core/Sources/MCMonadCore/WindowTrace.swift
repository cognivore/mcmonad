import ApplicationServices
import MCLog
import MCWindowModel
import os

enum FocusStep: String {
    // macOS-originated focus signals (we receive these)
    case nsWorkspaceActivation     // NSWorkspace.didActivateApplicationNotification
    case skylightFrontmost         // SkyLight 1508 frontmostApplicationChanged

    // Haskell-originated focus commands (we receive these from IPC)
    case cmdFocusWindow            // command or focused-window query

    // Internal steps of WindowFocus.focus (we initiate these)
    case cmdFocusActivate          // NSRunningApplication.activate()
    case cmdFocusSLPS              // _SLPSSetFrontProcessWithOptions
    case cmdFocusKey               // makeKeyWindow synthetic event
    case cmdFocusRaise             // AX kAXRaiseAction

    // Outgoing events from Swift to Haskell
    case emitFrontAppChanged       // socketServer.send(.frontAppChanged(...))
    case emitFocusedWindowChanged  // socketServer.send(.focusedWindowChanged(...))
}

enum FrameStep: String {
    case cmdSetFramesBegin
    case preMove          // SkyLight bounds before any AX writes in this batch
    case cmdAxSize        // the plan may stage a position before resizing
    case cmdAxPos
    case cmdAxResolveFail
    case cmdFullscreenSkip
    case cmdHideMove      // parking attempt and AXWindowService.FrameWrite result
    case cmdShowRaise     // failed raises only
    case observed         // coalesced SkyLight move or resize notification

    // Notifications can miss our own writes while updates are disabled.
    // Read the bounds after the batch. A defied or unresolved move gets
    // another check after 500 ms, unless superseded by a new layout.
    case verified
    case reverified
}

/// One counter per stream. The order of writes to stderr can differ from
/// the order the observers took their sequence numbers. Correlate FRAME
/// and FOCUS with the timestamp and window identity. Never put a title
/// in result or extra. Only the short TitleHash is suitable for logging.
struct WindowTrace: Sendable {
    enum Event {
        case focus(FocusStep)
        case frame(FrameStep, CGRect? = nil)
    }

    /// A process or an unresolved observation supplies only part of an
    /// address. Only a complete address may have a process-salted title hash.
    enum Subject {
        case none, process(pid_t), unresolved(UInt32)
        case window(WindowTarget, TitleHash? = nil)
    }

    private let focus, frame: OSAllocatedUnfairLock<UInt64>

    init(start: UInt64 = 0) {
        focus = OSAllocatedUnfairLock(initialState: start)
        frame = OSAllocatedUnfairLock(initialState: start)
    }

    func line(
        _ event: Event, _ subject: Subject = .none,
        result: String? = nil, extra: String? = nil, trusted: () -> Bool = AXIsProcessTrusted
    ) -> String {
        func next(_ sequence: OSAllocatedUnfairLock<UInt64>) -> UInt64 {
            sequence.withLock { value in
                value &+= 1
                return value
            }
        }
        var line: String
        let detail: String
        switch event {
        case .focus(let step):
            line = "FOCUS seq=\(next(focus)) src=\(step.rawValue)"
            detail = "axTrusted=\(trusted() ? "YES" : "NO")"
        case .frame(let step, let rect):
            line = "FRAME seq=\(next(frame)) src=\(step.rawValue)"
            detail = "rect=\(rect?.compactDescription ?? "-")"
        }
        switch subject {
        case .none: line += " wid=- pid=- \(detail)"
        case .process(let pid): line += " wid=- pid=\(pid) \(detail)"
        case .unresolved(let id): line += " wid=\(id) pid=- \(detail)"
        case .window(let target, let hash):
            line += " wid=\(target.windowId) pid=\(target.pid) \(detail)"
            if let hash { line += " tHash=\(hash.value)" }
        }
        if let result { line += " result=\(result)" }
        if let extra { line += " \(extra)" }
        return line
    }
}

private let windowTrace = WindowTrace()

func trace(
    _ event: WindowTrace.Event, _ subject: WindowTrace.Subject = .none,
    result: String? = nil, extra: String? = nil
) {
    logStderr(windowTrace.line(event, subject, result: result, extra: extra) + "\n")
}
