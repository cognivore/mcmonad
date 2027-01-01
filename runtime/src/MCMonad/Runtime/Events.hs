-- | The ordered stream from the window server. Native identity changes
-- share a short read-ahead window. Focus checks have their own deadline.
module MCMonad.Runtime.Events (eventLoop, handleEvent, pairBurst) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, forever, guard, unless, when)
import Data.Int (Int32)
import Data.List (find)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Time.Clock (getCurrentTime)
import Data.Word (Word32)
import GHC.Clock (getMonotonicTimeNSec)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC
import MCMonad.Kernel (Desktop, stackWindows, canReplace)
import MCMonad.Kernel.Geometry (relativeFrame)
import MCMonad.Runtime.Config (MConfig(..))
import qualified MCMonad.Runtime.Focus as Focus
import MCMonad.Runtime.Operations

eventLoop :: EventReader -> (Event -> M ()) -> [Event] -> M ()
eventLoop reader dispatch deferred = do
    mapM_ dispatch deferred
    let deliver event = tryCollapseBurst reader event >>= mapM_ dispatch
    forever $ do
        pending <- gets pendingWorkspaceFocus
        case pending of
            Nothing -> io (readEvent reader) >>= deliver
            Just check -> do
                now <- io getMonotonicTimeNSec
                let due = checkAfterNS check
                if now >= due
                    then Focus.confirm check
                    else io (readEventBefore reader due) >>= mapM_ deliver

-- A destroy carries only a WindowServer number. Resolve it against
-- the same pre-batch snapshot no matter which observation came first.
findByWindowId :: Word32 -> [WindowRef] -> Maybe WindowRef
findByWindowId wid = find ((== wid) . wrWindowId)

eventPid :: Desktop l -> Event -> Maybe Int32
eventPid _  (WindowCreated wi)  = Just (wiPid wi)
eventPid ws (WindowDestroyed w) = wrPid <$> findByWindowId w (stackWindows ws)
eventPid _  _                   = Nothing

-- Some apps swap a window's native identity over a few milliseconds.
-- A native popup closing beside a new window looks just like a swap.
-- It must never donate its geometry to the new window.
tryCollapseBurst :: EventReader -> Event -> M [Event]
tryCollapseBurst reader event = do
    ws <- gets windowset
    case eventPid ws event of
        Nothing -> pure [event]
        Just pid -> do
            batch <- io $ threadDelay 30_000 >> drainReadyEvents reader
            let events = event : batch
            natives <- gets nativeFloats
            case pairBurst ws pid events of
                Just (old, new, rest) | Map.notMember old natives ->
                    userCodeDef events (handleManagedReplacement old new >> pure rest)
                _ -> pure events

-- | Only the first two stateful events can become one replacement.
-- A click, a control request or another lifecycle event must see the
-- desktop at its own position in the stream. Keep unknown cases ordered.
pairBurst :: Desktop l -> Int32 -> [Event] -> Maybe (WindowRef, WindowInfo, [Event])
pairBurst ws pid events =
    case filter stateful events of
        WindowCreated info : WindowDestroyed wid : rest -> pair wid info rest
        WindowDestroyed wid : WindowCreated info : rest -> pair wid info rest
        _ -> Nothing
  where
    stateful Ready = False
    stateful QueryWindowsResponse{} = False
    stateful QueryScreensResponse{} = False
    stateful IgnoredEvent{} = False
    stateful _ = True
    sameOwner = (== Just pid) . eventPid ws
    pair wid info rest = do
        guard (wiPid info == pid && not (any sameOwner rest))
        old <- findByWindowId wid (stackWindows ws)
        guard (canReplace ws old (WindowRef (wiWindowId info) pid))
        pure (old, info, filter (not . sameOwner) events)

handleEvent :: (Event -> Maybe (M ())) -> Bool -> MConfig Layout
            -> Map.Map Int (M ()) -> Event -> M ()
handleEvent extension debug cfg keys event = do
    when debug $ io $ logTS $ "EVENT: " ++ eventLogSummary event
    case event of
        WindowCreated info -> created cfg info
        WindowDestroyed wid -> destroyed wid
        WindowTitleChanged wid pid title -> do
            let w = WindowRef wid pid
            old <- gets (Map.lookup w . windowMetadata)
            when (maybe False ((/= title) . wmTitle) old) $ do
                modify $ \s -> s
                    { windowMetadata = Map.adjust (\m -> m { wmTitle = title }) w (windowMetadata s) }
                notifySnapshot WindowSnapshot
        WindowFrameDefied wid pid want actual -> repairFrame wid pid want actual
        WindowFrameChanged wid rect -> frameChanged wid rect
        WindowDragCompleted wid pid rect -> dropped (WindowRef wid pid) rect
        FocusedWindowChanged wid pid -> Focus.changed (WindowRef wid pid)
        FocusedWindowQueryResponse ticket wid pid -> Focus.answer ticket (Just (WindowRef wid pid))
        FocusedWindowQueryEmpty ticket -> Focus.answer ticket Nothing
        FrontAppChanged pid -> Focus.frontApp pid
        MouseEnteredWindow wid pid ->
            when (focusFollowsMouse cfg) (Focus.mouseEntered (WindowRef wid pid))
        UserMouseDown -> Focus.mouseDown
        ScreensChanged screens -> rescreen screens
        HotkeyPressed key -> forM_ (Map.lookup key keys) revealing
        Ready -> pure ()
        QueryWindowsResponse _ -> pure ()
        QueryScreensResponse _ -> pure ()
        IgnoredEvent _ ->
            io $ logTS "mcmonad: ignoring unknown wire message (peer text withheld for privacy)"
        _ -> forM_ (extension event) id

created :: MConfig Layout -> WindowInfo -> M ()
created cfg info = do
    modify $ \s -> s { emptyWorkspaceGuardUntil = Nothing }
    restored <- restorePlacement info
    unless restored $ do
        manage info (manageHook cfg)
        pending <- gets pendingScratchpad
        forM_ pending $ \name -> do
            let w = WindowRef (wiWindowId info) (wiPid info)
            modify $ \s -> s
                { scratchpads = Map.insert name w (scratchpads s), pendingScratchpad = Nothing }
            windows (W.float w (W.RationalRect 0.1 0.05 0.8 0.6))

destroyed :: Word32 -> M ()
destroyed wid = do
    forgetPending wid
    modify $ \s -> s { frameRepairs = Map.delete wid (frameRepairs s) }
    ws <- gets windowset
    ignored <- gets ignoredWindows
    forM_ (findByWindowId wid (stackWindows ws ++ Set.toList ignored)) unmanage

frameChanged :: Word32 -> Rectangle -> M ()
frameChanged wid rect = do
    repair <- gets (Map.lookup wid . frameRepairs)
    forM_ repair $ \r -> repairFrame wid (frPid r) (frWant r) rect
    ws <- gets windowset
    let screens = map (screenRect . W.screenDetail) (W.screens ws)
    unless (frameIsParked screens rect) $
        forM_ (findByWindowId wid (stackWindows ws)) $ \w -> do
            shown <- gets (Set.member w . mapped)
            if shown then observeNative w rect ws else retryParking w

-- A native fullscreen transition can un-park many windows in one
-- silent sweep. One straggler's report is enough to reassert them all.
retryParking :: WindowRef -> M ()
retryParking w = do
    now <- io getCurrentTime
    asked <- gets (Map.lookup w . parkRetries)
    forM_ (parkRetry now asked) $ \retries -> do
        modify $ \s -> s { parkRetries = Map.insert w retries (parkRetries s) }
        reassertHiddenWindows

-- Ignore the old display's delayed frame during a move. Otherwise keep
-- the app's position and follow title-bar drags across screens.
observeNative :: WindowRef -> Rectangle -> WindowSet -> M ()
observeNative w rect ws = do
    native <- gets (Map.member w . nativeFloats)
    moving <- gets (Set.member w . movingNatives)
    let crossed = crossedScreenTag w rect ws
    when (native && (not moving || crossed == Nothing)) $ do
        modify $ \s -> s
            { nativeFloats = Map.insert w rect (nativeFloats s)
            , movingNatives = Set.delete w (movingNatives s) }
        forM_ crossed $ \tag -> windows (W.shiftWin tag w)

-- Option-drag transfers both membership and geometry.
dropped :: WindowRef -> Rectangle -> M ()
dropped w rect = do
    ws <- gets windowset
    when (W.member w ws) $ do
        let destination = screenAt rect ws
            tag = W.tag (W.workspace destination)
        case relativeFrame (W.screenDetail destination) rect of
            Nothing -> io $ logTS "Cannot represent this drop on the destination display. Keeping the previous placement. Retry the drag."
            Just relative -> do
                modify $ \s -> s
                    { nativeFloats = Map.adjust (const rect) w (nativeFloats s)
                    , movingNatives = Set.delete w (movingNatives s) }
                windows (W.float w relative . W.shiftWin tag w)
