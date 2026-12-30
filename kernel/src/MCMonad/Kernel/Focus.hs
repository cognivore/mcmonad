-- | Decisions at the boundary between commanded and observed focus.
-- Only an exact identity can move focus. A physical click disarms the
-- settling interval. A hidden window additionally requires confirmation.
module MCMonad.Kernel.Focus
    ( resolveFocusedWindow, visibleScreenWindows, onHiddenWorkspace
    , confirmedFocusTarget, FocusIntent(..), armingIntent
    , isFocusIntentTarget, armKillChurnSuppression, armEmptyWorkspaceGuard
    , shouldSuppressFrontApp, isIntentTargetPid, isSettlingEcho
    , isSettlingPidEcho, withinSettleWindow
    , settlingWindow, suppressFocusEcho, suppressAppEcho
    ) where

import Data.Int (Int32)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Time.Clock (UTCTime, NominalDiffTime, addUTCTime)
import Data.Word (Word32)
import qualified XMonad.StackSet as W

import MCMonad.Kernel.Types (WindowRef(..))

-- | Include the other displays. A visible window may take focus without
-- changing the set of displayed workspaces.
visibleScreenWindows :: W.StackSet i l a sid sd -> [a]
visibleScreenWindows = concatMap (W.integrate' . W.stack . W.workspace) . W.screens

-- | Whether a window is managed but on no screen, i.e. it sits on a hidden
-- workspace.
onHiddenWorkspace :: W.StackSet i l WindowRef sid sd -> WindowRef -> Bool
onHiddenWorkspace ws w = W.member w ws && w `notElem` visibleScreenWindows ws

-- | Preserve the exact identity learned from the AX focus query. The
-- membership check excludes unmanaged native windows; a managed answer is
-- returned unchanged, so another window sharing its PID cannot replace it.
confirmedFocusTarget
    :: WindowRef
    -> W.StackSet i l WindowRef sid sd
    -> Maybe WindowRef
confirmedFocusTarget focused ws
    | W.member focused ws = Just focused
    | otherwise           = Nothing

resolveFocusedWindow
    :: (Eq i, Eq sid)
    => Word32 -> Int32
    -> W.StackSet i l WindowRef sid sd
    -> Maybe (W.StackSet i l WindowRef sid sd)
resolveFocusedWindow wid pid ws
    | W.peek ws /= Just target && target `elem` visibleScreenWindows ws =
        Just (W.focusWindow target ws)
    | otherwise = Nothing
  where
    target = WindowRef wid pid

-- | On an empty workspace a targetless intent still suppresses echoes
-- from the windows moved on all the other screens, including hide writes.
data FocusIntent = FocusIntent
    { fiTarget      :: !(Maybe WindowRef)
    , fiSettling    :: !(Set WindowRef)
    , fiSettleUntil :: !UTCTime
    } deriving (Eq, Show)

-- | Keep the target armed until the user acts. Only the other windows
-- stop being echoes after the short AX settling interval.
suppressFocusEcho :: UTCTime -> WindowRef -> Maybe FocusIntent -> Bool
suppressFocusEcho now w intent =
    maybe False ((== Just w) . fiTarget) intent || settlingWindow now w intent

settlingWindow :: UTCTime -> WindowRef -> Maybe FocusIntent -> Bool
settlingWindow now w = maybe False $ \i ->
    withinSettleWindow now i && Set.member w (fiSettling i)

suppressAppEcho :: UTCTime -> Int32 -> Maybe FocusIntent -> Bool
suppressAppEcho now pid = maybe False $ \i ->
    isIntentTargetPid pid i || (withinSettleWindow now i && isSettlingPidEcho pid i)

-- Closing usually bounces after 100 ms. Launching on an empty workspace
-- can take longer and has explicit disarm events.
armKillChurnSuppression, armEmptyWorkspaceGuard :: UTCTime -> UTCTime
armKillChurnSuppression = addUTCTime 0.5
armEmptyWorkspaceGuard = addUTCTime 5

shouldSuppressFrontApp :: UTCTime -> Maybe UTCTime -> Bool
shouldSuppressFrontApp _   Nothing         = False
shouldSuppressFrontApp now (Just deadline) = now <= deadline

armingIntent :: UTCTime -> Set WindowRef -> Maybe WindowRef -> Maybe FocusIntent
armingIntent now settling target =
    Just (FocusIntent target settling (addUTCTime settleGrace now))
  where
    settleGrace :: NominalDiffTime
    settleGrace = 0.6

isFocusIntentTarget :: Word32 -> Int32 -> FocusIntent -> Bool
isFocusIntentTarget wid pid i = fiTarget i == Just (WindowRef wid pid)

isIntentTargetPid :: Int32 -> FocusIntent -> Bool
isIntentTargetPid pid i = maybe False ((== pid) . wrPid) (fiTarget i)

isSettlingEcho :: Word32 -> Int32 -> FocusIntent -> Bool
isSettlingEcho wid pid i = Set.member (WindowRef wid pid) (fiSettling i)

isSettlingPidEcho :: Int32 -> FocusIntent -> Bool
isSettlingPidEcho pid i = any ((== pid) . wrPid) (fiSettling i)

withinSettleWindow :: UTCTime -> FocusIntent -> Bool
withinSettleWindow now i = now <= fiSettleUntil i
