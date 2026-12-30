-- | Full desktop integration. The tiling runtime can run without this.
module MCMonad.Desktop
    ( buildOverlaySnapshot, pushOverlaySnapshot, attributeIgnoredWindows
    , showWindowPicker, showSpotlight, desktopEvent, publishDesktop
    ) where

import Control.Monad (when)
import Data.Int (Int32)
import Data.List (maximumBy, minimumBy)
import qualified Data.Map.Strict as M
import Data.Ord (comparing)
import qualified Data.Set as S
import Data.Word (Word32)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Debug (toggleDebugOverlays)
import MCMonad.IPC
import MCMonad.Runtime.Operations
    ( frameIsParked, rectOverlapArea, focusWindowAnywhere, revealing, viewWorkspace )

desktopEvent :: Event -> Maybe (M ())
desktopEvent MenuToggleDebug = Just toggleDebugOverlays
desktopEvent (MenuFocusWindow wid pid) = Just $ do
    let w = WindowRef wid pid
    known <- gets (W.member w . windowset)
    when known $ revealing $ focusWindowAnywhere w
desktopEvent (MenuViewWorkspace tag) = Just $ do
    known <- gets (any ((== tag) . W.tag) . W.workspaces . windowset)
    when known $ revealing $ viewWorkspace tag
desktopEvent (IgnoredAttributionQuery frame facts) = Just $ do
    ws <- gets windowset
    ignored <- gets ignoredWindows
    let wids = attributeIgnoredWindows ignored ws frame facts
    withConnection $ \conn -> io $ sendCommand conn (IgnoredAttributionReply frame wids)
desktopEvent _ = Nothing

publishDesktop :: SnapshotPoint -> M ()
publishDesktop WindowSnapshot = pushOverlaySnapshot
publishDesktop Indicator = do
    tag <- gets (W.currentTag . windowset)
    mode <- gets inputMode
    let indicator = tag ++ if mode == "default" then "" else " \x2020"
    withConnection $ \conn -> io $ sendCommand conn (SetWorkspaceIndicator indicator)

-- ---------------------------------------------------------------------------
-- Overlay / menubar snapshot
--
-- Snapshot of the WindowSet pushed to mcmonad-core on every 'windows'
-- call. The core daemon caches it for the menubar workspace tree and,
-- when 'debugOverlays' is on, repaints the per-screen overlay layer
-- from it.

-- | Build a fresh 'OverlaySnapshot' from the current 'MState'. Pure
-- with respect to IPC — emits no commands; the caller decides where
-- to send the result.
--
-- Note: window titles and other AX metadata live in 'windowMetadata'.
-- They cross the IPC boundary as plaintext here because the consumer
-- is on the user's own screen (menu rendering, overlay rendering).
-- We do not log them to disk; that path runs through
-- mcmonad-core's salted 'TitleHash'.
buildOverlaySnapshot :: M OverlaySnapshot
buildOverlaySnapshot = do
    ws    <- gets windowset
    meta  <- gets windowMetadata
    rects <- gets windowRects
    dbg   <- gets debugOverlays
    let focused = W.peek ws
        mkScreen scr = OverlayScreenEntry
            { oseScreenId     = let S s = W.screen scr in s
            , oseFrame        = screenRect (W.screenDetail scr)
            , oseWorkspaceTag = W.tag (W.workspace scr)
            , oseIsActive     = W.screen scr == W.screen (W.current ws)
            , oseWindows      = workspaceWindows ws meta rects focused (W.workspace scr)
            }
        mkHidden wsp = OverlayHiddenWorkspace
            { ohwTag     = W.tag wsp
            , ohwWindows = workspaceWindows ws meta rects focused wsp
            }
        screens = map mkScreen (W.current ws : W.visible ws)
        hidden  = map mkHidden (W.hidden ws)
    ignored <- gets ignoredWindows
    return OverlaySnapshot
        { osDebugOverlays    = dbg
        , osScreens          = screens
        , osHiddenWorkspaces = hidden
        , osIgnoredWindows   = map (\wr -> OverlayIgnoredWindow
                                        { oiwWindowId = wrWindowId wr
                                        , oiwPid      = wrPid wr
                                        }) (S.toList ignored)
        }

-- | Build a snapshot of the current state and push it to mcmonad-core
-- as a single 'SetOverlayState' command. Use this from focus-event
-- handlers that update 'windowset' via 'modify' (and therefore bypass
-- 'windows', which is the regular snapshot push site at step 10b):
-- without it, the debug overlay's blue focused-label and the menubar
-- workspace tree stay stuck on the previous focus.
pushOverlaySnapshot :: M ()
pushOverlaySnapshot = do
    snap <- buildOverlaySnapshot
    conn <- asks connection
    io $ sendCommand conn (SetOverlayState snap)

-- | Build the per-window entries for one workspace.
workspaceWindows
    :: WindowSet
    -> M.Map WindowRef WindowMetadata
    -> M.Map WindowRef Rectangle
    -> Maybe WindowRef
    -> WindowSpace
    -> [OverlayWindowEntry]
workspaceWindows ws meta rects focused wsp =
    [ OverlayWindowEntry
        { oweWindowId     = wrWindowId w
        , owePid          = wrPid w
        , oweAppName      = wmAppName  =<< M.lookup w meta
        , oweTitle        = wmTitle    =<< M.lookup w meta
        , oweBundleId     = wmBundleId =<< M.lookup w meta
        , oweWorkspaceTag = Just tag
        , oweFrame        = M.findWithDefault zeroRect w rects
        , oweIsFocused    = Just w == focused
        , oweIsFloating   = M.member w floatingMap
        }
    | w <- W.integrate' (W.stack wsp)
    ]
  where
    tag         = W.tag wsp
    floatingMap = W.floating ws
    zeroRect    = Rectangle 0 0 0 0

-- | The ignored windows (see 'MCMonad.ManageHook.doIgnore') that belong to
-- the screen nearest a queried screen frame. mcmonad-core supplies each
-- ignored window's live frame; the brain alone knows the screens. A window
-- is parked (see 'frameIsParked') and parked windows belong to no screen.
-- Otherwise its home is the screen it overlaps most. Only windows in
-- 'ignoredWindows' are considered.
attributeIgnoredWindows
    :: S.Set WindowRef -> W.StackSet String l a ScreenId ScreenDetail -> Rectangle
    -> [(Word32, Int32, Rectangle)] -> [Word32]
attributeIgnoredWindows ignored ws target facts =
    [ wid | (wid, pid, fr) <- facts
          , S.member (WindowRef wid pid) ignored
          , not (frameIsParked (map snd screens) fr)
          , homeOf fr == nearest ]
  where
    screens = [ (W.screen s, screenRect (W.screenDetail s)) | s <- W.screens ws ]
    nearest = fst (minimumBy (comparing (\(_, r) -> originDist2 r target)) screens)
    homeOf fr = fst (maximumBy (comparing (\(_, r) -> rectOverlapArea fr r)) screens)
    originDist2 a b =
        (rect_x a - rect_x b) ^ (2 :: Int) + (rect_y a - rect_y b) ^ (2 :: Int)

-- | Open the fuzzy window-search dropdown. The daemon owns the picker
-- UI; a selection returns as a 'MCMonad.IPC.MenuFocusWindow' event,
-- which reuses the menubar dropdown's focus-and-jump path.
showWindowPicker :: M ()
showWindowPicker = do
    conn <- asks connection
    io $ sendCommand conn ShowWindowPicker

-- | Open the Spotlight launcher in a given mode: @"command"@ (the command
-- runner + app launcher + voice), @"window"@ (fuzzy window search) or
-- @"new-window"@ (@"command"@ with a @!@ typed: one more window of an app, on
-- this workspace). The
-- daemon owns the UI and cycles modes on @Tab@; a window selection comes
-- back as a 'MCMonad.IPC.MenuFocusWindow' event (same focus-and-jump path
-- as 'showWindowPicker'), while app launch and timers are handled entirely
-- daemon-side.
showSpotlight :: String -> M ()
showSpotlight mode = do
    conn <- asks connection
    io $ sendCommand conn (ShowSpotlight mode)
