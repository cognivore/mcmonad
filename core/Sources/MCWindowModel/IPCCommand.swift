import Foundation
import CoreGraphics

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

/// A reply must echo the caller's exact nonzero integer, including IDs
/// outside the range that a floating-point number can represent exactly.
package struct FocusQueryID: Decodable, Sendable {
    let value: UInt64

    package init(from decoder: Decoder) throws {
        let field = try decoder.singleValueContainer()
        value = try field.decode(UInt64.self)
        guard value != 0 else {
            throw DecodingError.dataCorruptedError(
                in: field, debugDescription: "Cannot match a focus reply to request ID zero. Use a positive ID."
            )
        }
    }
}

package enum IPCCommand: Decodable, Sendable {
    case setFrames(frames: [FrameAssignment])
    case focusWindow(windowId: UInt32, pid: Int32)
    /// The user asked to see this window or, with none, an empty workspace:
    /// go to the macOS Space that shows it.
    case reveal(window: (windowId: UInt32, pid: Int32)?)
    case hideWindows([WindowTarget])
    case showWindows([WindowTarget])
    case queryWindows
    case queryScreens
    case registerHotkeys(hotkeys: [HotkeySpec])
    case closeWindow(windowId: UInt32, pid: Int32)
    case warpMouse(x: Double, y: Double)
    case queryFocusedWindow(id: FocusQueryID)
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
        let container = try decoder.container(keyedBy: WireKey.self)
        let cmd = try container.decode(CmdType.self, forKey: .cmd)
        switch cmd {
        case .setFrames:
            self = .setFrames(frames: try container.distinctWindows(.frames, by: \.windowId))
        case .focusWindow:
            let target = try container.windowTarget()
            self = .focusWindow(windowId: target.windowId, pid: target.pid)
        case .reveal:
            self = .reveal(window: try container.windowTargetIfPresent())
        case .hideWindows:
            self = .hideWindows(try container.distinctWindows(.windows, by: \.windowId))
        case .showWindows:
            self = .showWindows(try container.distinctWindows(.windows, by: \.windowId))
        case .queryWindows:
            self = .queryWindows
        case .queryScreens:
            self = .queryScreens
        case .registerHotkeys:
            let hotkeys = try container.decode([HotkeySpec].self, forKey: .hotkeys)
            self = .registerHotkeys(hotkeys: hotkeys)
        case .closeWindow:
            let target = try container.windowTarget()
            self = .closeWindow(windowId: target.windowId, pid: target.pid)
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
            self = .queryFocusedWindow(id: try container.decode(FocusQueryID.self, forKey: .id))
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
            let window = try container.windowTargetIfPresent()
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
