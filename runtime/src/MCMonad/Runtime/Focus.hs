-- | Turn native notifications into exact, confirmed focus changes.
-- A command echo, an application activation and a physical click have
-- different authority. Only the last one clears every focus guard.
module MCMonad.Runtime.Focus
    ( changed, frontApp, mouseEntered, mouseDown, confirm, answer ) where

import Control.Monad (forM_, unless, when)
import Data.Int (Int32)
import Data.Maybe (isNothing)
import qualified Data.Set as Set
import Data.Time.Clock (UTCTime, getCurrentTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Kernel.Focus (settlingWindow, suppressFocusEcho, suppressAppEcho)
import MCMonad.Runtime.Display (reassertHiddenWindows, supersedeFocus, windows)
import MCMonad.Runtime.Navigation (focusWindowAnywhere, queryFocusedWindow, requestFocus)
import qualified MCMonad.Runtime.Queries as Queries

changed :: WindowRef -> M ()
changed target = withWindowSet $ \ws ->
    -- A retired owner cannot cancel the current layout's focus guard.
    forM_ (W.findTag target ws) $ \tag -> do
        unlessGuarded $ \now -> do
            intent <- gets focusIntent
            let hidden = tag `notElem` map (W.tag . W.workspace) (W.screens ws)
                suppressed = if hidden then settlingWindow else suppressFocusEcho
            unless (suppressed now target intent) $ do
                unless hidden $ do
                    when (W.peek ws == Just target) (modify supersedeFocus)
                    modify $ \s -> s { focusIntent = Nothing }
                consider ws target tag
        -- Clicking a window that drifted on screen after a Space change
        -- can report focus without activating a different application.
        shown <- gets mapped
        when (Set.notMember target shown) reassertHiddenWindows

-- The frontmost app need not have an AX focus yet. A confirmed
-- activation is also a chance to undo a silent macOS un-park sweep.
frontApp :: Int32 -> M ()
frontApp pid = unlessGuarded $ \now -> do
    intent <- gets focusIntent
    unless (suppressAppEcho now pid intent) $ do
        modify $ \s -> s { focusIntent = Nothing }
        askNative (Just pid) $ \actual -> when (wrPid actual == pid) $ do
            ws <- gets windowset
            forM_ (W.findTag actual ws) (consider ws actual)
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
consider :: WindowSet -> WindowRef -> String -> M ()
consider ws target tag
    | tag == W.currentTag ws = when (W.peek ws /= Just target) (windows (W.focusWindow target))
    | otherwise = do
        pending <- gets pendingWorkspaceFocus
        unless (fmap checkTarget pending == Just target) $ do
            now <- io getMonotonicTimeNSec
            modify $ \s -> s { pendingWorkspaceFocus =
                Just (WorkspaceFocusCheck target (now + 250_000_000)) }

-- The event loop calls this when the monotonic deadline expires.
confirm :: WorkspaceFocusCheck -> M ()
confirm check = do
    modify $ \s -> s { pendingWorkspaceFocus = Nothing }
    unlessGuarded $ \_ -> askNative Nothing $ \actual -> do
        ws <- gets windowset
        when (actual == checkTarget check && W.member actual ws) $
            focusWindowAnywhere actual

unlessGuarded :: (UTCTime -> M ()) -> M ()
unlessGuarded action = do
    now <- io getCurrentTime
    suppress <- gets suppressFrontAppUntil
    empty <- gets emptyWorkspaceGuardUntil
    unless (any (shouldSuppressFrontApp now) [suppress, empty]) (action now)

-- Capture the origin without retaining the entire desktop in a callback.
-- A newer activation supersedes older reads even when the stack stays
-- put or the latest native query returns empty.
askNative :: Maybe Int32 -> (WindowRef -> M ()) -> M ()
askNative activating follow = do
    modify supersedeFocus
    let origin s = (focusEpoch s, W.currentTag (windowset s), W.peek (windowset s))
    (!epoch, !tag, !focused) <- gets origin
    shown <- gets mapped
    let mode = case activating of
            Just pid | fmap wrPid focused /= Just pid, any ((== pid) . wrPid) shown ->
                Queries.RetryEmptyAt epoch
            _ -> Queries.Once
    requestFocus mode $ \actual -> unlessGuarded $ \_ -> do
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
    forM_ callback $ \(mode, run) -> case (mode, target) of
        (_, Just actual) -> userCodeDef () (run actual)
        (Queries.RetryEmptyAt epoch, Nothing) -> unlessGuarded $ \_ -> do
            current <- gets focusEpoch
            pending <- gets pendingWorkspaceFocus
            when (current == epoch && isNothing pending) (queryFocusedWindow run)
        _ -> pure ()
