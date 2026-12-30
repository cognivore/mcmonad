{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

-- | Commands the brain may send. The kernel never serializes its plans.
module MCMonad.Wire.Command
    ( Command(..), LinkNotice(..), LinkPlan(..)
    , FrameAssignment(..), HotkeySpec(..)
    , OverlaySnapshot(..), OverlayScreenEntry(..), OverlayHiddenWorkspace(..)
    , OverlayIgnoredWindow(..), OverlayWindowEntry(..)
    ) where

import Data.Aeson ((.=))
import qualified Data.Aeson as Aeson
import qualified Data.ByteString.Lazy as LBS
import Data.Int (Int32)
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)
import Data.Word (Word32)
import GHC.Generics (Generic)

import MCMonad.Core (Rectangle, Timer(..), WindowRef(..))
import qualified MCMonad.Wire.Control as Control

-- | What the notification about a quiet delivery names: the workspace the
-- link came from, if known, and the one of the window it opened in, if
-- there was one to choose.
data LinkNotice = LinkNotice
    { lnFrom :: !(Maybe String)
    , lnTo   :: !(Maybe String)
    } deriving (Eq, Show)

data LinkPlan
    = ShowIn !(Maybe WindowRef)
      -- ^ Bring this browser window to the user and open the link in it.
      -- 'Nothing': the browser has no window here, and makes its own.
    | QuietlyIn !(Maybe WindowRef) !LinkNotice
      -- ^ Open the link without changing what the user sees, and say so.
    deriving (Eq, Show)

-- | Commands sent from the Haskell brain to the Swift daemon.
data Command
    = SetFrames [FrameAssignment]
    | FocusWindow !Word32 !Int32
    | Reveal !(Maybe (Word32, Int32))
      -- ^ The user asked to see this window or, with 'Nothing', an empty
      -- workspace: go to the macOS Space that shows it. A native
      -- fullscreen window has a Space of its own, which neither
      -- 'FocusWindow' nor 'ShowWindows' enters or leaves. Only ever sent
      -- for something the user did ('MCMonad.Main.revealing'): a window
      -- that opens or closes by itself must not take them out of a game.
    | HideWindows [Word32]
    | ShowWindows [Word32]
    | QueryWindows
    | QueryScreens
    | RegisterHotkeys [HotkeySpec]
    | CloseWindow !Word32 !Int32
    | SetWorkspaceIndicator !String
    | WarpMouse !Double !Double
    | SetDebugOverlays !Bool
    | SetOverlayState !OverlaySnapshot
    | QueryFocusedWindow
      -- ^ Ask the daemon which window macOS currently considers focused
      -- (the frontmost app's AX focused window). Answered asynchronously
      -- with a 'FocusedWindowQueryResponse' event. Used whenever a caller
      -- needs the real focused window rather than mcmonad's own
      -- 'MCMonad.Core.MState.windowset' -- e.g. the "jump to the active
      -- window's workspace" hotkey (StackSet focus does not follow a Dock
      -- click into an off-screen workspace) and closing the focused
      -- window (a 'MCMonad.ManageHook.doIgnore'd window is never a
      -- 'windowset' member at all).
    | ShowWindowPicker
      -- ^ Ask the daemon to open the fuzzy window-search dropdown. The
      -- daemon owns the UI; selection comes back as a 'MenuFocusWindow'
      -- event, reusing the menubar dropdown's focus path.
    | ShowSpotlight !String
      -- ^ Ask the daemon to open the Spotlight launcher in a given mode
      -- (@"command"@, @"window"@, @"later"@ or @"new-window"@; anything
      -- else opens command mode). Command mode runs the app launcher,
      -- timer, and voice input entirely inside mcmonad-core; window mode
      -- behaves like 'ShowWindowPicker'. @Tab@ cycles modes once open.
      -- Window selection returns as a 'MenuFocusWindow' event; app launch
      -- and timers are handled daemon-side and need no reply.
    | SetOcrIndex !Bool
      -- ^ Turn the daemon's in-memory OCR index of displayed windows on or
      -- off ('MCMonad.Config.ocrIndex'). Sent once at startup; the text
      -- it gathers never comes back over this socket.
    | SetLinkBrowsers ![String]
      -- ^ 'MCMonad.Config.linkBrowsers', by bundle identifier. Sent once at
      -- startup.
    | OpenLink !Int !LinkPlan
      -- ^ Answer to 'LinkOpened': what to do with the link of that number.
    | WorkspaceReply !Text !(Maybe LinkNotice) !Control.Reply
    | IgnoredAttributionReply !Rectangle [Word32]
      -- ^ Answer to 'IgnoredAttributionQuery': the ignored windows whose
      -- home screen is the screen nearest the echoed frame. Matched on
      -- the Swift side by that frame.
    | SetTimers [Timer]
      -- ^ Authoritative list of running countdown timers. The brain owns
      -- timer state and resends the whole list whenever it changes (and
      -- once on startup, to resume restored timers); the daemon renders
      -- the menubar countdown from it and fires reminders off its own
      -- clock. See 'MCMonad.Core.Timer' and 'MCMonad.Operations.pushTimers'.
    deriving (Show, Generic)

-- | One window entry in the menubar / debug overlay snapshot.
-- 'oweFrame' is the intended frame (top-left origin, same convention
-- as 'wiFrame').
data OverlayWindowEntry = OverlayWindowEntry
    { oweWindowId     :: !Word32
    , owePid          :: !Int32
    , oweAppName      :: !(Maybe Text)
    , oweTitle        :: !(Maybe Text)
    , oweBundleId     :: !(Maybe Text)
    , oweWorkspaceTag :: !(Maybe String)
    , oweFrame        :: !Rectangle
    , oweIsFocused    :: !Bool
    , oweIsFloating   :: !Bool
    } deriving (Show, Generic)

-- | A workspace visible on a specific screen.
data OverlayScreenEntry = OverlayScreenEntry
    { oseScreenId     :: !Int
    , oseFrame        :: !Rectangle
    , oseWorkspaceTag :: !String
    , oseIsActive     :: !Bool
    , oseWindows      :: ![OverlayWindowEntry]
    } deriving (Show, Generic)

-- | A workspace not currently displayed on any screen.
data OverlayHiddenWorkspace = OverlayHiddenWorkspace
    { ohwTag     :: !String
    , ohwWindows :: ![OverlayWindowEntry]
    } deriving (Show, Generic)

-- | A window the manage hook explicitly ignored (see
-- 'MCMonad.ManageHook.doIgnore'). mcmonad never positions or hides these,
-- so there's no frame or workspace tag to report — just identity.
-- mcmonad-core resolves the live AX frame itself and attributes the
-- window to whichever screen it's actually sitting on.
data OverlayIgnoredWindow = OverlayIgnoredWindow
    { oiwWindowId :: !Word32
    , oiwPid      :: !Int32
    } deriving (Show, Generic)

-- | Snapshot of the WindowSet, sent on every 'windows' call. Drives
-- both the menubar workspace tree and the debug overlay.
data OverlaySnapshot = OverlaySnapshot
    { osDebugOverlays    :: !Bool
    , osScreens          :: ![OverlayScreenEntry]
    , osHiddenWorkspaces :: ![OverlayHiddenWorkspace]
    , osIgnoredWindows   :: ![OverlayIgnoredWindow]
    } deriving (Show, Generic)

instance Aeson.ToJSON OverlayWindowEntry where
    toJSON OverlayWindowEntry{..} = Aeson.object
        [ "windowId"     .= oweWindowId
        , "pid"          .= owePid
        , "appName"      .= oweAppName
        , "title"        .= oweTitle
        , "bundleId"     .= oweBundleId
        , "workspaceTag" .= oweWorkspaceTag
        , "frame"        .= oweFrame
        , "isFocused"    .= oweIsFocused
        , "isFloating"   .= oweIsFloating
        ]

instance Aeson.ToJSON OverlayScreenEntry where
    toJSON OverlayScreenEntry{..} = Aeson.object
        [ "screenId"     .= oseScreenId
        , "frame"        .= oseFrame
        , "workspaceTag" .= oseWorkspaceTag
        , "isActive"     .= oseIsActive
        , "windows"      .= oseWindows
        ]

instance Aeson.ToJSON OverlayHiddenWorkspace where
    toJSON OverlayHiddenWorkspace{..} = Aeson.object
        [ "tag"     .= ohwTag
        , "windows" .= ohwWindows
        ]

instance Aeson.ToJSON OverlayIgnoredWindow where
    toJSON OverlayIgnoredWindow{..} = Aeson.object
        [ "windowId" .= oiwWindowId
        , "pid"      .= oiwPid
        ]

instance Aeson.ToJSON OverlaySnapshot where
    toJSON OverlaySnapshot{..} = Aeson.object
        [ "debugOverlays"    .= osDebugOverlays
        , "screens"          .= osScreens
        , "hiddenWorkspaces" .= osHiddenWorkspaces
        , "ignoredWindows"   .= osIgnoredWindows
        ]

-- | A frame assignment: position a specific window at a specific rectangle.
data FrameAssignment = FrameAssignment
    { faWindowId :: !Word32
    , faPid      :: !Int32
    , faFrame    :: !Rectangle
    } deriving (Show, Generic)

-- | A hotkey registration specification.
data HotkeySpec = HotkeySpec
    { hsId        :: !Int
    , hsKeyCode   :: !Word32
    , hsModifiers :: !Word32
    } deriving (Show, Generic)

instance Aeson.ToJSON FrameAssignment where
    toJSON (FrameAssignment wid pid frame) = Aeson.object
        [ "windowId" .= wid
        , "pid"      .= pid
        , "frame"    .= frame
        ]

instance Aeson.ToJSON HotkeySpec where
    toJSON (HotkeySpec hid kc mods) = Aeson.object
        [ "id"        .= hid
        , "keyCode"   .= kc
        , "modifiers" .= mods
        ]

instance Aeson.ToJSON Command where
    toJSON (SetFrames frames) = Aeson.object
        [ "cmd"    .= ("set-frames" :: Text)
        , "frames" .= frames
        ]
    toJSON (FocusWindow wid pid) = Aeson.object
        [ "cmd"      .= ("focus-window" :: Text)
        , "windowId" .= wid
        , "pid"      .= pid
        ]
    toJSON (Reveal target) = Aeson.object $
        ("cmd" .= ("reveal" :: Text))
        : concat [ ["windowId" .= wid, "pid" .= pid] | Just (wid, pid) <- [target] ]
    toJSON (HideWindows wids) = Aeson.object
        [ "cmd"       .= ("hide-windows" :: Text)
        , "windowIds" .= wids
        ]
    toJSON (ShowWindows wids) = Aeson.object
        [ "cmd"       .= ("show-windows" :: Text)
        , "windowIds" .= wids
        ]
    toJSON QueryWindows = Aeson.object
        [ "cmd" .= ("query-windows" :: Text)
        ]
    toJSON QueryScreens = Aeson.object
        [ "cmd" .= ("query-screens" :: Text)
        ]
    toJSON (RegisterHotkeys specs) = Aeson.object
        [ "cmd"     .= ("register-hotkeys" :: Text)
        , "hotkeys" .= specs
        ]
    toJSON (CloseWindow wid pid) = Aeson.object
        [ "cmd"      .= ("close-window" :: Text)
        , "windowId" .= wid
        , "pid"      .= pid
        ]
    toJSON (SetWorkspaceIndicator tag) = Aeson.object
        [ "cmd" .= ("set-workspace-indicator" :: Text)
        , "tag" .= tag
        ]
    toJSON (WarpMouse x y) = Aeson.object
        [ "cmd" .= ("warp-mouse" :: Text)
        , "x"   .= x
        , "y"   .= y
        ]
    toJSON (SetDebugOverlays on) = Aeson.object
        [ "cmd" .= ("set-debug-overlays" :: Text)
        , "on"  .= on
        ]
    toJSON (SetOverlayState snap) = Aeson.object
        [ "cmd"      .= ("set-overlay-state" :: Text)
        , "snapshot" .= snap
        ]
    toJSON QueryFocusedWindow = Aeson.object
        [ "cmd" .= ("query-focused-window" :: Text)
        ]
    toJSON ShowWindowPicker = Aeson.object
        [ "cmd" .= ("show-window-picker" :: Text)
        ]
    toJSON (ShowSpotlight mode) = Aeson.object
        [ "cmd"  .= ("show-spotlight" :: Text)
        , "mode" .= mode
        ]
    toJSON (SetTimers ts) = Aeson.object
        [ "cmd"    .= ("set-timers" :: Text)
        , "timers" .= map timerJSON ts
        ]
    toJSON (SetOcrIndex on) = Aeson.object
        [ "cmd" .= ("set-ocr-index" :: Text)
        , "on"  .= on
        ]
    toJSON (SetLinkBrowsers browsers) = Aeson.object
        [ "cmd"      .= ("set-link-browsers" :: Text)
        , "bundleIds" .= browsers
        ]
    toJSON (OpenLink ident plan) = Aeson.object $
        [ "cmd" .= ("open-link" :: Text), "id" .= ident ]
        ++ case plan of
            ShowIn target -> ("quiet" .= False) : window target
            QuietlyIn target (LinkNotice from to) ->
                [ "quiet" .= True, "from" .= from, "workspace" .= to ] ++ window target
      where
        window target = concat [ ["windowId" .= wrWindowId w, "pid" .= wrPid w] | Just w <- [target] ]
    -- The public reply is a complete JSON line shared with mcmonadctl.
    -- Swift relays it verbatim. Notice fields stay on the private channel.
    toJSON (WorkspaceReply ident notice reply) = Aeson.object
        [ "cmd" .= ("workspace-reply" :: Text), "id" .= ident
        , "from" .= (notice >>= lnFrom), "workspace" .= (notice >>= lnTo)
        , "reply" .= decodeUtf8 (LBS.toStrict (Aeson.encode reply))
        ]
    toJSON (IgnoredAttributionReply frame wids) = Aeson.object
        [ "cmd"         .= ("ignored-attribution-reply" :: Text)
        , "screenFrame" .= frame
        , "windowIds"   .= wids
        ]

-- | Wire encoding of one 'Timer'. 'tmFireAt' is absolute POSIX epoch
-- seconds so the daemon's countdown matches @Date().timeIntervalSince1970@.
timerJSON :: Timer -> Aeson.Value
timerJSON t = Aeson.object
    [ "id"        .= tmId t
    , "label"     .= tmLabel t
    , "fireAt"    .= tmFireAt t
    , "workspace" .= tmWorkspace t
    , "durationSec" .= tmDurationSec t
    ]
