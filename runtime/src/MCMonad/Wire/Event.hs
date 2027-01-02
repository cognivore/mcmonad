{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

-- | Decode the daemon's events, including responses to explicit queries.
module MCMonad.Wire.Event
    ( protocolVersion, Event(..), WindowInfo(..), ScreenInfo(..)
    , parseIgnoredFact, windowRef, metadataFromInfo, eventLogSummary
    ) where

import Data.Aeson ((.:), (.:?), (.!=))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Types as Aeson
import Data.Int (Int32)
import qualified Data.Set as Set
import Data.Text (Text)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic)

import MCMonad.Core (Rectangle, WindowMetadata(..), WindowRef(..), ScreenRole, parseRole, fitsCountdown)
import MCMonad.Kernel.Geometry (validScreen)
import qualified MCMonad.Wire.Control as Control

-- | A release includes both peers. The launcher checks the configuration
-- sidecar and the brain verifies the daemon before sending any commands.
protocolVersion :: Int
protocolVersion = 22

-- | Events received from the Swift daemon.
data Event
    = WindowCreated WindowInfo
    | WindowDestroyed !Word32
    | WindowTitleChanged !Word32 !Int32 !(Maybe Text)
    | WindowFrameChanged !Word32 !Rectangle
    | WindowFrameDefied !Word32 !Int32 !Rectangle !Rectangle
      -- ^ A SetFrames readback found the window off its wanted frame:
      -- window id, pid, wanted frame, actual frame. A fact from Swift;
      -- whether to re-send is decided by the brain.
    | FrontAppChanged !Int32
    | FocusedWindowChanged !Word32 !Int32
    | FocusedWindowQueryResponse !Word64 !Word32 !Int32
    | FocusedWindowQueryEmpty !Word64
      -- ^ Only these two replies may complete a matching native focus request.
    | ScreensChanged [ScreenInfo]
    | HotkeyPressed !Int
    | MouseEnteredWindow !Word32 !Int32
    | WindowDragCompleted !Word32 !Int32 !Rectangle
    | LinkOpened !Int [Int32] !(Maybe WindowRef) !Bool
      -- ^ A program opened a link: a number to answer with ('OpenLink'), the
      -- program's process and its ancestors nearest first (none when it had
      -- already exited), the browser window last used, and whether another
      -- can be picked without disturbing the user. The link stays in the
      -- daemon.
    | WorkspaceRequest !Text !Double [Int32] !(Either Control.Failure Control.Request)
      -- ^ The daemon assigns the id, issue time and peer's process ancestry.
    | UserMouseDown
      -- ^ A global mouse-down event fired somewhere on the system.
      -- Surfaced by the click listener in mcmonad-core. Used by the
      -- focus-event dispatch as a "user intent has just happened"
      -- signal: any 'focusIntent' in flight is cleared so the AX /
      -- NSWorkspace notification that follows the click is treated as
      -- authoritative rather than a bounce echo.
    | MenuToggleDebug
    | MenuFocusWindow !Word32 !Int32
    | MenuViewWorkspace !String
    | TimerStart !Double !String
      -- ^ Start a fresh countdown from the Spotlight launcher: @seconds@,
      -- @label@. The brain stamps the current workspace as the origin and
      -- journals a @started@ event.
    | TimerSnooze !Double !String !String
      -- ^ Re-arm a fired timer from its reminder card: @seconds@, @label@,
      -- and the original origin @workspace@ (carried forward, not the
      -- current one). Journals a @snoozed@ event. Split from 'TimerStart'
      -- so the journal can tell a fresh timer from a snooze.
    | TimerFired !Int
      -- ^ The daemon's clock reached a timer's deadline (by id). The brain
      -- journals @fired@ and drops it from state so it can't resurrect.
    | TimerCancel !Int
      -- ^ The user cancelled a still-running timer from the menubar (by id).
      -- Journals @cancelled@.
    | TimerCancelAll
      -- ^ The user cancelled every running timer from the menubar. Journals
      -- one @cancelled@ per timer.
    | TimerDismiss !String !String
      -- ^ The user clicked Dismiss on a reminder card: @label@, @workspace@.
      -- The timer is already gone from state (it fired), so the card carries
      -- its own data. Journals @dismissed@; no state change.
    | TimerJump !String !String
      -- ^ The user clicked "Jump to workspace" on a reminder card: @label@,
      -- origin @workspace@. The brain switches to that workspace and journals
      -- @jumped@. (Distinct from 'MenuViewWorkspace' so the journal can
      -- attribute the switch to a timer.)
    | IgnoredAttributionQuery !Rectangle [(Word32, Int32, Rectangle)]
      -- ^ Swift asks where the ignored windows belong: the screen frame
      -- being queried, and each ignored window's window id, pid and live
      -- AX frame (windows without a readable frame are left out). A fact
      -- from Swift; the attribution is computed by the brain.
    | Ready
    | QueryWindowsResponse [WindowInfo]
    | QueryScreensResponse [ScreenInfo]
    | IgnoredEvent !Text
      -- ^ A wire message we cannot decode as a known event or response.
      -- Produced by the parser instead of failing, so an IPC version
      -- skew (or a future event variant a stale binary doesn't know
      -- about) drops a single message rather than killing the loop.
    deriving (Show, Generic)

-- | Content-free diagnostics. Never render an entire event: titles, timer
-- labels, workspace names and unknown peer fields may contain private text.
eventLogSummary :: Event -> String
eventLogSummary event = case event of
    WindowCreated info           -> "WindowCreated " ++ show (wiWindowId info, wiPid info)
    WindowDestroyed wid          -> "WindowDestroyed " ++ show wid
    WindowTitleChanged wid pid _ -> "WindowTitleChanged " ++ show (wid, pid) ++ " [title withheld]"
    WindowFrameChanged wid rect  -> "WindowFrameChanged " ++ show (wid, rect)
    WindowFrameDefied wid pid want actual -> "WindowFrameDefied " ++ show (wid, pid, want, actual)
    FrontAppChanged pid          -> "FrontAppChanged " ++ show pid
    FocusedWindowChanged wid pid -> "FocusedWindowChanged " ++ show (wid, pid)
    FocusedWindowQueryResponse ticket wid pid -> "FocusedWindowQueryResponse " ++ show (ticket, wid, pid)
    FocusedWindowQueryEmpty ticket -> "FocusedWindowQueryEmpty " ++ show ticket
    ScreensChanged screens       -> "ScreensChanged count=" ++ show (length screens)
    HotkeyPressed key            -> "HotkeyPressed " ++ show key
    MouseEnteredWindow wid pid   -> "MouseEnteredWindow " ++ show (wid, pid)
    WindowDragCompleted wid pid rect -> "WindowDragCompleted " ++ show (wid, pid, rect)
    UserMouseDown                -> "UserMouseDown"
    MenuToggleDebug              -> "MenuToggleDebug"
    MenuFocusWindow wid pid      -> "MenuFocusWindow " ++ show (wid, pid)
    MenuViewWorkspace _          -> "MenuViewWorkspace [workspace withheld]"
    TimerStart seconds _         -> "TimerStart seconds=" ++ show seconds ++ " [label withheld]"
    TimerSnooze seconds _ _      -> "TimerSnooze seconds=" ++ show seconds ++ " [label/workspace withheld]"
    TimerFired ident             -> "TimerFired " ++ show ident
    TimerCancel ident            -> "TimerCancel " ++ show ident
    TimerCancelAll               -> "TimerCancelAll"
    TimerDismiss _ _             -> "TimerDismiss [label/workspace withheld]"
    TimerJump _ _                -> "TimerJump [label/workspace withheld]"
    LinkOpened ident pids _ retarget -> "LinkOpened " ++ show (ident, pids, retarget)
    WorkspaceRequest {} -> "WorkspaceRequest [arguments withheld]"
    IgnoredAttributionQuery frame facts -> "IgnoredAttributionQuery " ++ show frame ++ " count=" ++ show (length facts)
    Ready                        -> "Ready"
    QueryWindowsResponse windows -> "QueryWindowsResponse count=" ++ show (length windows)
    QueryScreensResponse screens -> "QueryScreensResponse count=" ++ show (length screens)
    IgnoredEvent _               -> "IgnoredEvent [peer text withheld]"

-- | Information about a window, received from the Swift daemon.
data WindowInfo = WindowInfo
    { wiWindowId            :: !Word32
    , wiPid                 :: !Int32
    , wiTitle               :: !(Maybe Text)
    , wiAppName             :: !(Maybe Text)
    , wiBundleId            :: !(Maybe Text)
    , wiSubrole             :: !(Maybe Text)
    , wiIsDialog            :: !Bool
    , wiIsFixedSize         :: !Bool
    , wiHasCloseButton      :: !Bool
    , wiHasFullscreenButton :: !Bool
    , wiFrame               :: !Rectangle
    } deriving (Show, Generic)

-- | Information about a screen/display. 'siRole' is what the daemon
-- decided the display is for (see "MCMonad.Affinity").
data ScreenInfo = ScreenInfo
    { siScreenId :: !Int
    , siFrame    :: !Rectangle
    , siRole     :: !ScreenRole
    } deriving (Show, Generic)

-- | Keep the process owner with the window number through every arrival.
windowRef :: WindowInfo -> WindowRef
windowRef wi = WindowRef (wiWindowId wi) (wiPid wi)

-- | Project the metadata subset of a 'WindowInfo' for caching in the
-- 'MCMonad.Core.MState' window-metadata map.
metadataFromInfo :: WindowInfo -> WindowMetadata
metadataFromInfo wi = WindowMetadata
    { wmAppName  = wiAppName wi
    , wmTitle    = wiTitle wi
    , wmBundleId = wiBundleId wi
    , wmSubrole  = wiSubrole wi
    }

-- Only a concrete WindowInfo can create or restore a managed window.
-- An app-change notification, in contrast, need not have a live target.
positive :: (Ord a, Num a) => String -> a -> Aeson.Parser a
positive field n
    | n > 0     = pure n
    | otherwise = fail ("Expected a positive " ++ field)

instance Aeson.FromJSON WindowInfo where
    parseJSON = Aeson.withObject "WindowInfo" $ \v -> WindowInfo
        <$> (v .: "windowId" >>= positive "window ID")
        <*> (v .: "pid" >>= positive "process ID")
        <*> v .:? "title"
        <*> v .:? "appName"
        <*> v .:? "bundleId"
        <*> v .:? "subrole"
        <*> v .:? "isDialog"    .!= False
        <*> v .:? "isFixedSize" .!= False
        <*> v .:? "hasCloseButton"      .!= True
        <*> v .:? "hasFullscreenButton" .!= True
        <*> v .:  "frame"

instance Aeson.FromJSON ScreenInfo where
    parseJSON = Aeson.withObject "ScreenInfo" $ \v -> ScreenInfo
        <$> v .: "screenId"
        <*> (v .: "frame" >>= screenFrame)
        <*> (v .: "role" >>= \s -> maybe (fail ("unknown screen role: " ++ s)) pure (parseRole s))
      where
        screenFrame r
            | validScreen r = pure r
            | otherwise = fail "A display needs positive width and height to place windows"

-- | One ignored window in an 'IgnoredAttributionQuery'.
parseIgnoredFact :: Aeson.Value -> Aeson.Parser (Word32, Int32, Rectangle)
parseIgnoredFact = Aeson.withObject "IgnoredFact" $ \v ->
    (,,) <$> v .: "windowId" <*> v .: "pid" <*> v .: "frame"

-- Each enumeration describes one instant. The same window ID under two
-- different PIDs is just as ambiguous as the same entry repeated twice.
distinct :: Ord k => (a -> k) -> [a] -> Aeson.Parser [a]
distinct key xs = go Set.empty xs
  where
    go _ [] = pure xs
    go seen (x:rest)
        | Set.member k seen = fail "Each enumerated ID must have exactly one owner"
        | otherwise         = go (Set.insert k seen) rest
      where k = key x

instance Aeson.FromJSON Event where
    parseJSON = Aeson.withObject "Event" $ \v -> do
        -- Swift sends events with "event" key and query responses with "response" key
        let tryEvent = v .:? "event" :: Aeson.Parser (Maybe Text)
            tryResponse = v .:? "response" :: Aeson.Parser (Maybe Text)
            interval = do
                seconds <- v .: "seconds"
                if seconds > 0 && fitsCountdown seconds then pure seconds
                    else fail "A timer needs a positive interval within the countdown range"
        mEvt <- tryEvent
        mResp <- tryResponse
        case (mEvt, mResp) of
            (Just evt, _) -> case evt of
                "window-created"       -> WindowCreated      <$> Aeson.parseJSON (Aeson.Object v)
                "window-destroyed"     -> WindowDestroyed    <$> v .: "windowId"
                "window-title-changed" -> WindowTitleChanged <$> v .: "windowId" <*> v .: "pid" <*> v .:? "title"
                "window-frame-changed" -> WindowFrameChanged <$> v .: "windowId" <*> v .: "frame"
                "window-frame-defied"  -> WindowFrameDefied <$> v .: "windowId" <*> v .: "pid" <*> v .: "want" <*> v .: "frame"
                "front-app-changed"    -> FrontAppChanged    <$> v .: "pid"
                "focused-window-changed" -> FocusedWindowChanged <$> v .: "windowId" <*> v .: "pid"
                "focused-window-query-response" -> FocusedWindowQueryResponse
                    <$> (v .: "id" >>= positive "focus request ID")
                    <*> (v .: "windowId" >>= positive "window ID")
                    <*> (v .: "pid" >>= positive "process ID")
                "focused-window-query-empty" -> FocusedWindowQueryEmpty
                    <$> (v .: "id" >>= positive "focus request ID")
                "screens-changed"      -> ScreensChanged     <$> (v .: "screens" >>= distinct siScreenId)
                "ignored-attribution-query" -> IgnoredAttributionQuery <$> v .: "screenFrame" <*> (v .: "windows" >>= traverse parseIgnoredFact)
                "hotkey-pressed"       -> HotkeyPressed      <$> v .: "hotkeyId"
                "mouse-entered-window" -> MouseEnteredWindow <$> v .: "windowId" <*> v .: "pid"
                "window-drag-completed" -> WindowDragCompleted <$> v .: "windowId" <*> v .: "pid" <*> v .: "frame"
                "user-mouse-down"      -> pure UserMouseDown
                "workspace-request"    -> WorkspaceRequest <$> v .: "id" <*> v .: "issued"
                    <*> v .: "senderPids" <*> (Control.parseRequest <$> v .: "args")
                "link-opened"          -> LinkOpened <$> v .: "id" <*> v .: "senderPids"
                    <*> (v .:? "windowId" >>= traverse (\w -> WindowRef w <$> v .: "pid"))
                    <*> v .: "retarget"
                "menu-toggle-debug"    -> pure MenuToggleDebug
                "menu-focus-window"    -> MenuFocusWindow <$> v .: "windowId" <*> v .: "pid"
                "menu-view-workspace"  -> MenuViewWorkspace <$> v .: "tag"
                "timer-start"          -> TimerStart <$> interval <*> v .: "label"
                "timer-snooze"         -> TimerSnooze <$> interval <*> v .: "label" <*> v .: "workspace"
                "timer-fired"          -> TimerFired <$> v .: "id"
                "timer-cancel"         -> TimerCancel <$> v .: "id"
                "timer-cancel-all"     -> pure TimerCancelAll
                "timer-dismiss"        -> TimerDismiss <$> v .: "label" <*> v .: "workspace"
                "timer-jump"           -> TimerJump <$> v .: "label" <*> v .: "workspace"
                "ready" -> do
                    version <- v .: "protocolVersion"
                    if version == protocolVersion then pure Ready
                    else fail "The daemon and brain require the same protocol version"
                other                  -> pure (IgnoredEvent other)
            (_, Just resp) -> case resp of
                "windows" -> QueryWindowsResponse <$> (v .: "windows" >>= distinct wiWindowId)
                "screens" -> QueryScreensResponse <$> (v .: "screens" >>= distinct siScreenId)
                other     -> pure (IgnoredEvent ("response:" <> other))
            _ -> pure (IgnoredEvent "<no event or response key>")
