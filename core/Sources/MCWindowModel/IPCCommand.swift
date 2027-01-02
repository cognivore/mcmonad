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
    case openLink(id: Int, window: WindowTarget?, quiet: Bool, from: String?, workspace: String?)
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
    case focusWindow(WindowTarget)
    /// The user asked to see this window or, with none, an empty workspace:
    /// go to the macOS Space that shows it.
    case reveal(window: WindowTarget?)
    case hideWindows([WindowTarget])
    case showWindows([WindowTarget])
    case queryWindows
    case queryScreens
    case registerHotkeys(hotkeys: [HotkeySpec])
    case closeWindow(WindowTarget)
    case warpMouse(x: Double, y: Double)
    case queryFocusedWindow(id: FocusQueryID)
    case desktop(DesktopCommand)

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        // Decode the wire spelling directly into the command that can be dispatched.
        switch try container.decode(String.self, forKey: .cmd) {
        case "set-frames":
            self = .setFrames(frames: try container.distinctWindows(.frames, by: \.windowId))
        case "focus-window":
            self = .focusWindow(try container.windowTarget())
        case "reveal":
            self = .reveal(window: try container.windowTargetIfPresent())
        case "hide-windows":
            self = .hideWindows(try container.distinctWindows(.windows, by: \.windowId))
        case "show-windows":
            self = .showWindows(try container.distinctWindows(.windows, by: \.windowId))
        case "query-windows":
            self = .queryWindows
        case "query-screens":
            self = .queryScreens
        case "register-hotkeys":
            self = .registerHotkeys(hotkeys: try container.decode([HotkeySpec].self, forKey: .hotkeys))
        case "close-window":
            self = .closeWindow(try container.windowTarget())
        case "set-workspace-indicator":
            self = .desktop(.setWorkspaceIndicator(tag: try container.decode(String.self, forKey: .tag)))
        case "warp-mouse":
            let x = try container.decode(Double.self, forKey: .x)
            let y = try container.decode(Double.self, forKey: .y)
            self = .warpMouse(x: x, y: y)
        case "set-debug-overlays":
            self = .desktop(.setDebugOverlays(on: try container.decode(Bool.self, forKey: .on)))
        case "set-overlay-state":
            self = .desktop(.setOverlayState(snapshot: try container.decode(OverlaySnapshot.self, forKey: .snapshot)))
        case "query-focused-window":
            self = .queryFocusedWindow(id: try container.decode(FocusQueryID.self, forKey: .id))
        case "show-window-picker":
            self = .desktop(.showSpotlight(mode: "window"))
        case "show-spotlight":
            let mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "command"
            self = .desktop(.showSpotlight(mode: mode))
        case "set-timers":
            self = .desktop(.setTimers(timers: try container.decode([TimerSpec].self, forKey: .timers)))
        case "set-ocr-index":
            self = .desktop(.setOcrIndex(on: try container.decode(Bool.self, forKey: .on)))
        case "set-link-browsers":
            self = .desktop(.setLinkBrowsers(bundleIds: try container.decode([String].self, forKey: .bundleIds)))
        case "open-link":
            let window = try container.windowTargetIfPresent()
            self = .desktop(.openLink(
                id: try container.decode(Int.self, forKey: .id), window: window,
                quiet: try container.decode(Bool.self, forKey: .quiet),
                from: try container.decodeIfPresent(String.self, forKey: .from),
                workspace: try container.decodeIfPresent(String.self, forKey: .workspace)
            ))
        case "workspace-reply":
            self = .desktop(.workspaceReply(
                id: try container.decode(UUID.self, forKey: .id),
                reply: try container.decode(String.self, forKey: .reply),
                from: try container.decodeIfPresent(String.self, forKey: .from),
                workspace: try container.decodeIfPresent(String.self, forKey: .workspace)
            ))
        case "ignored-attribution-reply":
            let frame = try container.decode(FlatRect.self, forKey: .screenFrame).cgRect
            let windowIds = try container.decode([UInt32].self, forKey: .windowIds)
            self = .desktop(.ignoredAttributionReply(screenFrame: frame, windowIds: windowIds))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .cmd, in: container,
                debugDescription: "Unknown command for window protocol \(windowProtocolVersion). No action was taken."
            )
        }
    }
}
