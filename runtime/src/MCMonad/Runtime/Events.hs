-- | The ordered stream from the window server. Native identity changes
-- share a short read-ahead window. Focus checks have their own deadline.
module MCMonad.Runtime.Events (eventLoop, handleEvent, pairBurst) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, forever, guard, unless, when)
import Control.Monad.State (get)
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
import MCMonad.Runtime.Display (acceptFrame)
import qualified MCMonad.Runtime.Focus as Focus
import MCMonad.Runtime.Operations
import MCMonad.Wire.Event (windowRef)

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
pairBurst ws pid events = do
    (prefix, a:xs) <- pure (span inert events)
    (middle, b:rest) <- pure (span inert xs)
    (wid, info) <- case (a, b) of
        (WindowCreated wi, WindowDestroyed w) -> Just (w, wi)
        (WindowDestroyed w, WindowCreated wi) -> Just (w, wi)
        _ -> Nothing
    guard (wiPid info == pid && pid `notElem` [wiPid wi | WindowCreated wi <- rest])
    let destroyedIds = Set.fromList [w | WindowDestroyed w <- rest]
    guard (not (destroyedByOwner destroyedIds windowsBefore))
    old <- findByWindowId wid windowsBefore
    guard (canReplace ws old (windowRef info))
    pure (old, info, prefix ++ middle ++ rest)
  where
    inert Ready = True
    inert QueryWindowsResponse{} = True
    inert QueryScreensResponse{} = True
    inert IgnoredEvent{} = True
    inert _ = False
    windowsBefore = stackWindows ws
    -- Resolve only the numbers in the tail. The first owner wins even
    -- if a damaged input contains the same window number twice.
    destroyedByOwner _ [] = False
    destroyedByOwner ids (WindowRef number owner:more)
        | Set.null ids = False
        | Set.member number ids = owner == pid || destroyedByOwner (Set.delete number ids) more
        | otherwise = destroyedByOwner ids more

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
            let w = windowRef info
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
    s <- get
    let ws = windowset s
        screens = map (screenRect . W.screenDetail) (W.screens ws)
        observe w
            | Set.notMember w (mapped s) = retryParking w
            | Map.notMember w (nativeFloats s) = pure ()
            -- A delayed frame from the old screen is not a title-bar drag.
            | Set.member w (movingNatives s), Just _ <- crossed = pure ()
            | otherwise = do
                acceptFrame w rect
                forM_ crossed $ \tag -> windows (W.shiftWin tag w)
          where crossed = crossedScreenTag w rect ws
    -- A layout owns a tile's size. An app owns its native window, so
    -- only a verified refusal can spend a cross-display move retry.
    case Map.lookup wid (frameRepairs s) of
        Just r | Map.member (WindowRef wid (frPid r)) (windowRects s) ->
            repairFrame wid (frPid r) (frWant r) rect
        _ -> unless (frameIsParked screens rect) $
            forM_ (findByWindowId wid (stackWindows ws)) observe

-- A native fullscreen transition can un-park many windows in one
-- silent sweep. One straggler's report is enough to reassert them all.
retryParking :: WindowRef -> M ()
retryParking w = do
    now <- io getCurrentTime
    asked <- gets (Map.lookup w . parkRetries)
    forM_ (parkRetry now asked) $ \retries -> do
        modify $ \s -> s { parkRetries = Map.insert w retries (parkRetries s) }
        reassertHiddenWindows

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
                acceptFrame w rect
                windows (W.float w relative . W.shiftWin tag w)
