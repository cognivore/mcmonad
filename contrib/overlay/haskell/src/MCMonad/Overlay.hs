module MCMonad.Overlay
    ( overlayEvent, buildOverlaySnapshot, pushOverlaySnapshot, attributeIgnoredWindows
    ) where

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
import MCMonad.Runtime.Operations (frameIsParked, rectOverlapArea)

overlayEvent :: Event -> Maybe (M ())
overlayEvent MenuToggleDebug = Just toggleDebugOverlays
overlayEvent (IgnoredAttributionQuery frame facts) = Just $ do
    ws <- gets windowset
    ignored <- gets ignoredWindows
    let wids = attributeIgnoredWindows ignored ws frame facts
    sendToCore (IgnoredAttributionReply frame wids)
overlayEvent _ = Nothing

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
buildOverlaySnapshot = gets snapshot

snapshot :: MState -> OverlaySnapshot
snapshot MState{windowset = ws, windowMetadata = meta, windowRects = rects,
                debugOverlays = debug, ignoredWindows = ignored} = OverlaySnapshot
    { osDebugOverlays    = debug
    , osScreens          = map screen (W.screens ws)
    , osHiddenWorkspaces = [OverlayHiddenWorkspace (W.tag wsp) (entries wsp) | wsp <- W.hidden ws]
    , osIgnoredWindows   = [OverlayIgnoredWindow wid pid | WindowRef wid pid <- S.toAscList ignored]
    }
  where
    focused = W.peek ws
    screen scr = OverlayScreenEntry
        { oseScreenId     = let S s = W.screen scr in s
        , oseFrame        = screenRect (W.screenDetail scr)
        , oseWorkspaceTag = W.tag (W.workspace scr)
        , oseIsActive     = W.screen scr == W.screen (W.current ws)
        , oseWindows      = entries (W.workspace scr)
        }
    entries wsp =
        [ OverlayWindowEntry
            { oweWindowId     = wid
            , owePid          = pid
            , oweAppName      = wmAppName  =<< info
            , oweTitle        = wmTitle    =<< info
            , oweBundleId     = wmBundleId =<< info
            , oweWorkspaceTag = Just (W.tag wsp)
            , oweFrame        = M.findWithDefault (Rectangle 0 0 0 0) w rects
            , oweIsFocused    = Just w == focused
            , oweIsFloating   = M.member w (W.floating ws)
            }
        | w@(WindowRef wid pid) <- W.integrate' (W.stack wsp)
        , let info = M.lookup w meta
        ]

-- | Build a snapshot of the current state and push it to mcmonad-core
-- as a single 'SetOverlayState' command. Use this from focus-event
-- handlers that update 'windowset' via 'modify' (and therefore bypass
-- 'windows', which is the regular snapshot push site at step 10b):
-- without it, the debug overlay's blue focused-label and the menubar
-- workspace tree stay stuck on the previous focus.
pushOverlaySnapshot :: M ()
pushOverlaySnapshot = buildOverlaySnapshot >>= sendToCore . SetOverlayState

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
