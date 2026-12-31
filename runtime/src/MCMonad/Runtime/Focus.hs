-- | Turn native notifications into exact, confirmed focus changes.
-- A command echo, an application activation and a physical click have
-- different authority. Only the last one clears every focus guard.
module MCMonad.Runtime.Focus
    ( changed, frontApp, mouseEntered, mouseDown, confirm, answer ) where

import Control.Monad (forM_, unless, when)
import Data.Int (Int32)
import qualified Data.Set as Set
import Data.Time.Clock (getCurrentTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Kernel.Focus
    ( confirmedFocusTarget, onHiddenWorkspace, settlingWindow, suppressFocusEcho, suppressAppEcho )
import MCMonad.Runtime.Display (reassertHiddenWindows, supersedeFocus, windows)
import MCMonad.Runtime.Navigation (focusWindowAnywhere, queryFocusedWindow)
import qualified MCMonad.Runtime.Queries as Queries

changed :: WindowRef -> M ()
changed target@(WindowRef wid pid) = do
    ws <- gets windowset
    -- A retired owner cannot cancel the current layout's focus guard.
    when (W.member target ws) $ do
        unlessGuarded $ do
            intent <- gets focusIntent
            now <- io getCurrentTime
            if onHiddenWorkspace ws target
                then unless (settlingWindow now target intent) (consider target)
                else unless (suppressFocusEcho now target intent) $ do
                    when (W.peek ws == Just target) (modify supersedeFocus)
                    modify $ \s -> s { focusIntent = Nothing }
                    forM_ (resolveFocusedWindow wid pid ws) $ \focused ->
                        if W.currentTag focused == W.currentTag ws
                            then windows (const focused)
                            else consider target
        -- Clicking a window that drifted on screen after a Space change
        -- can report focus without activating a different application.
        shown <- gets mapped
        when (Set.notMember target shown) reassertHiddenWindows

-- The frontmost app need not have an AX focus yet. A confirmed
-- activation is also a chance to undo a silent macOS un-park sweep.
frontApp :: Int32 -> M ()
frontApp pid = unlessGuarded $ do
    intent <- gets focusIntent
    now <- io getCurrentTime
    unless (suppressAppEcho now pid intent) $ do
        modify $ \s -> s { focusIntent = Nothing }
        askNative $ \actual -> when (wrPid actual == pid) $ do
            ws <- gets windowset
            forM_ (confirmedFocusTarget actual ws) consider
            reassertHiddenWindows

mouseEntered :: WindowRef -> M ()
mouseEntered target@(WindowRef wid pid) = do
    ws <- gets windowset
    intent <- gets focusIntent
    now <- io getCurrentTime
    -- A layout can move a window under the stationary pointer.
    unless (settlingWindow now target intent) $
        forM_ (resolveFocusedWindow wid pid ws) (windows . const)

mouseDown :: M ()
mouseDown = modify $ \s -> (supersedeFocus s)
    { focusIntent = Nothing, movingNatives = Set.empty, suppressFrontAppUntil = Nothing }

-- macOS can hand focus to a different workspace about 100 ms before
-- reporting the close. Give the local survivor priority. Repeated
-- notifications of the same target share the original deadline.
consider :: WindowRef -> M ()
consider target = do
    ws <- gets windowset
    forM_ (W.findTag target ws) $ \tag ->
        if tag == W.currentTag ws
            then when (W.peek ws /= Just target) (focusWindowAnywhere target)
            else do
                pending <- gets pendingWorkspaceFocus
                unless (fmap checkTarget pending == Just target) $ do
                    now <- io getMonotonicTimeNSec
                    modify $ \s -> s { pendingWorkspaceFocus =
                        Just (WorkspaceFocusCheck target (now + 250_000_000)) }

-- The event loop calls this when the monotonic deadline expires.
confirm :: WorkspaceFocusCheck -> M ()
confirm check = do
    modify $ \s -> s { pendingWorkspaceFocus = Nothing }
    unlessGuarded $ askNative $ \actual -> do
        ws <- gets windowset
        when (actual == checkTarget check && W.member actual ws) $
            focusWindowAnywhere actual

unlessGuarded :: M () -> M ()
unlessGuarded action = do
    now <- io getCurrentTime
    suppress <- gets suppressFrontAppUntil
    empty <- gets emptyWorkspaceGuardUntil
    unless (any (shouldSuppressFrontApp now) [suppress, empty]) action

-- Capture the origin without retaining the entire desktop in a callback.
-- A newer activation supersedes older reads even when the stack stays
-- put or the latest native query returns empty.
askNative :: (WindowRef -> M ()) -> M ()
askNative follow = do
    modify supersedeFocus
    let origin s = (focusEpoch s, W.currentTag (windowset s), W.peek (windowset s))
    (!epoch, !tag, !focused) <- gets origin
    queryFocusedWindow $ \actual -> unlessGuarded $ do
        after <- gets origin
        pending <- gets pendingWorkspaceFocus
        when (after == (epoch, tag, focused) && maybe True ((== actual) . checkTarget) pending)
            (follow actual)

-- Commit retirement before entering user code. A failed callback can
-- roll back its own actions without rearming a consumed request.
answer :: Word64 -> Maybe WindowRef -> M ()
answer ticket target = do
    (callback, rest) <- gets (Queries.finish ticket . pendingFocusQueries)
    modify $ \s -> s { pendingFocusQueries = rest }
    forM_ (callback <*> target) (userCodeDef ())
