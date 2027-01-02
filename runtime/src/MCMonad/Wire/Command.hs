{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE UndecidableInstances #-}

-- | Commands the brain may send. The kernel never serializes its plans.
module MCMonad.Wire.Command
    ( Command(..), LinkNotice(..), LinkPlan(..)
    , FrameAssignment(..), HotkeySpec(..)
    , OverlaySnapshot(..), OverlayScreenEntry(..), OverlayHiddenWorkspace(..)
    , OverlayIgnoredWindow(..), OverlayWindowEntry(..)
    ) where

import qualified Data.Aeson as Aeson
import qualified Data.ByteString.Lazy as LBS
import Data.Char (isLower, toLower)
import Data.Int (Int32)
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic, Rep)

import MCMonad.Core (Rectangle, Timer, WindowRef(..))
import qualified MCMonad.Wire.Control as Control
import qualified MCMonad.Wire.Instances as Wire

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
    | HideWindows [WindowRef]
    | ShowWindows [WindowRef]
    | QueryWindows
    | QueryScreens
    | RegisterHotkeys [HotkeySpec]
    | CloseWindow !Word32 !Int32
    | SetWorkspaceIndicator !String
    | WarpMouse !Double !Double
    | SetDebugOverlays !Bool
    | SetOverlayState !OverlaySnapshot
    | QueryFocusedWindow !Word64
      -- ^ The daemon echoes the request ID even when no window has focus.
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
      deriving Aeson.ToJSON via Record OverlayWindowEntry

-- | A workspace visible on a specific screen.
data OverlayScreenEntry = OverlayScreenEntry
    { oseScreenId     :: !Int
    , oseFrame        :: !Rectangle
    , oseWorkspaceTag :: !String
    , oseIsActive     :: !Bool
    , oseWindows      :: ![OverlayWindowEntry]
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record OverlayScreenEntry

-- | A workspace not currently displayed on any screen.
data OverlayHiddenWorkspace = OverlayHiddenWorkspace
    { ohwTag     :: !String
    , ohwWindows :: ![OverlayWindowEntry]
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record OverlayHiddenWorkspace

-- | A window the manage hook explicitly ignored (see
-- 'MCMonad.ManageHook.doIgnore'). mcmonad never positions or hides these,
-- so there's no frame or workspace tag to report — just identity.
-- mcmonad-core resolves the live AX frame itself and attributes the
-- window to whichever screen it's actually sitting on.
data OverlayIgnoredWindow = OverlayIgnoredWindow
    { oiwWindowId :: !Word32
    , oiwPid      :: !Int32
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record OverlayIgnoredWindow

-- | Snapshot of the WindowSet, sent on every 'windows' call. Drives
-- both the menubar workspace tree and the debug overlay.
data OverlaySnapshot = OverlaySnapshot
    { osDebugOverlays    :: !Bool
    , osScreens          :: ![OverlayScreenEntry]
    , osHiddenWorkspaces :: ![OverlayHiddenWorkspace]
    , osIgnoredWindows   :: ![OverlayIgnoredWindow]
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record OverlaySnapshot

-- | A frame assignment: position a specific window at a specific rectangle.
data FrameAssignment = FrameAssignment
    { faWindowId :: !Word32
    , faPid      :: !Int32
    , faFrame    :: !Rectangle
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record FrameAssignment

-- | A hotkey registration specification.
data HotkeySpec = HotkeySpec
    { hsId        :: !Int
    , hsKeyCode   :: !Word32
    , hsModifiers :: !Word32
    } deriving (Show, Generic)
      deriving Aeson.ToJSON via Record HotkeySpec

-- Only these wire records expose all their fields. The lower-case
-- Haskell prefixes disambiguate selectors (oweWindowId -> windowId).
-- Keep absent values as JSON null. Commands and domain types have
-- their own explicit projections below and in Wire.Instances.
wireRecord :: Aeson.Options
wireRecord = Aeson.defaultOptions { Aeson.fieldLabelModifier = key }
  where
    key field = case dropWhile isLower field of
        c:cs -> toLower c : cs
        []   -> field

-- One field policy for both public JSON values and direct socket encoding.
newtype Record a = Record a

instance (Generic a, Aeson.GToJSON Aeson.Zero (Rep a),
          Aeson.GToEncoding Aeson.Zero (Rep a)) => Aeson.ToJSON (Record a) where
    toJSON (Record a) = Aeson.genericToJSON wireRecord a
    toEncoding (Record a) = Aeson.genericToEncoding wireRecord a

instance Aeson.ToJSON Command where
    toJSON = Aeson.object . fields (Aeson..=)
    toEncoding = Aeson.pairs . mconcat . fields (Aeson..=)

-- Let Aeson choose a value or a streaming field. Keep the same schema.
fields :: (forall a. Aeson.ToJSON a => Aeson.Key -> a -> pair) -> Command -> [pair]
fields (.=) cmd = case cmd of
    SetFrames frames -> command "set-frames" ["frames" .= frames]
    FocusWindow wid pid -> command "focus-window" (windowFields (WindowRef wid pid))
    Reveal target -> command "reveal" (foldMap (windowFields . uncurry WindowRef) target)
    HideWindows targets -> command "hide-windows" ["windows" .= targets]
    ShowWindows targets -> command "show-windows" ["windows" .= targets]
    QueryWindows -> command "query-windows" []
    QueryScreens -> command "query-screens" []
    RegisterHotkeys keys -> command "register-hotkeys" ["hotkeys" .= keys]
    CloseWindow wid pid -> command "close-window" (windowFields (WindowRef wid pid))
    SetWorkspaceIndicator tag -> command "set-workspace-indicator" ["tag" .= tag]
    -- Preserve the byte budget of integral coordinates (10 instead of 10.0).
    WarpMouse x y -> command "warp-mouse" ["x" .= Aeson.toJSON x, "y" .= Aeson.toJSON y]
    SetDebugOverlays on -> command "set-debug-overlays" ["on" .= on]
    SetOverlayState snap -> command "set-overlay-state" ["snapshot" .= snap]
    QueryFocusedWindow ticket -> command "query-focused-window" ["id" .= ticket]
    ShowWindowPicker -> command "show-window-picker" []
    ShowSpotlight mode -> command "show-spotlight" ["mode" .= mode]
    SetTimers timers -> command "set-timers" ["timers" .= map (Aeson.genericToJSON wireRecord) timers]
    SetOcrIndex on -> command "set-ocr-index" ["on" .= on]
    SetLinkBrowsers browsers -> command "set-link-browsers" ["bundleIds" .= browsers]
    OpenLink ident plan -> command "open-link" $ "id" .= ident : case plan of
        ShowIn target -> "quiet" .= False : foldMap windowFields target
        QuietlyIn target (LinkNotice from to) ->
            ["quiet" .= True, "from" .= from, "workspace" .= to] ++ foldMap windowFields target
    -- Swift relays the complete public JSON reply verbatim to
    -- mcmonadctl. Notice fields stay on the private channel.
    WorkspaceReply ident notice reply -> command "workspace-reply"
        [ "id" .= ident, "from" .= (notice >>= lnFrom), "workspace" .= (notice >>= lnTo)
        , "reply" .= decodeUtf8 (LBS.toStrict (Aeson.encode reply))
        ]
    IgnoredAttributionReply frame wids -> command "ignored-attribution-reply"
        ["screenFrame" .= frame, "windowIds" .= wids]
  where
    command name more = "cmd" .= (name :: Text) : more
    windowFields = map (uncurry (.=)) . Wire.windowFields
