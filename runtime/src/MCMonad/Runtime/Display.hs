-- | Interpret the kernel's display plans. Every relayout, including repairs
-- and layout messages, goes through the same checked transition.
module MCMonad.Runtime.Display
    ( windows, followScreen, warpToFocus, initialLayout, reassertLayout, reassertHiddenWindows, repairFrame, supersedeFocus
    , onDisplay, acceptFrame, sendMessage, sendMessageWithNoRefresh
    , screenLayout, placeScreens
    ) where

import Control.Exception (Exception(..), evaluate, throwIO)
import Control.Monad (forM_, unless, when)
import Control.Monad.State (get)
import Data.Int (Int32)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust, isNothing)
import qualified Data.Set as S
import Data.Time.Clock (getCurrentTime)
import Data.Word (Word32)
import System.Environment (lookupEnv)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (Command(..), FrameAssignment(..), ScreenInfo(..), sendToCore)
import qualified MCMonad.Kernel as K
import MCMonad.Kernel.Affinity (placeForRoles, visibleRoles)
import MCMonad.Kernel.Geometry
    ( RepairStep(..), repairStep, retainRepairs, exhaustRepair, crossedScreenTag, frameIsParked )
import MCMonad.Runtime.StateFile (maybeSaveState)

-- | A saved assignment refers to the position in the display report.
-- Use the same numbering on startup, after a hotplug and in the log.
screenLayout :: [ScreenInfo] -> ([(ScreenId, ScreenDetail)], M.Map ScreenId ScreenRole, String)
screenLayout screens = (geometry, roles, "mcmonad: screens " ++ unwords labels)
  where
    indexed = zip [0..] screens
    geometry = [(S i, SD (siFrame si)) | (i, si) <- indexed]
    roles = M.fromDistinctAscList [(S i, siRole si) | (i, si) <- indexed]
    labels = [show i ++ "=" ++ roleName (siRole si) | (i, si) <- indexed]

-- | Apply the same role policy after restoring a session or reconnecting a display.
placeScreens :: MState -> MState
placeScreens s = case workspaceViewMode s of
    Classic -> s
    Affine -> s { windowset = placeForRoles (affinityRules s) (screenRoles s)
                                  (lastOnRole s) (workspaceOrder s) (windowset s) }

-- | Apply one edit, then interpret a complete display plan. The user's
-- layout sees the new workspace and any sticky moves before it runs.
windows :: (WindowSet -> WindowSet) -> M ()
windows edit = syncWindows Relayout (K.transition edit)

-- | In an affine view the pointer can also follow focus to another display
-- when automatic warping is off, or the new workspace has no tiled window.
followScreen :: (WindowSet -> WindowSet) -> M ()
followScreen edit = syncWindows Follow (K.transition edit)

initialLayout :: M ()
initialLayout = syncWindows Relayout K.initialLayout

reassertLayout :: M ()
reassertLayout = syncWindows Relayout K.reassertLayout

-- A repair can repeat one in-flight native move. Other native windows keep
-- the positions and sizes chosen by their applications.
data Refresh = Relayout | Follow | Retry WindowRef Rectangle

syncWindows :: Refresh
            -> (K.Snapshot (Layout WindowRef) -> Either K.Problem (K.Transition (Layout WindowRef)))
            -> M ()
syncWindows refresh prepare = do
    moving <- gets movingNatives
    before <- gets $ \s -> K.Snapshot
        { K.desktop = windowset s
        , K.mapped = mapped s
        , K.sticky = sticky s
        , K.native = nativeFloats s
        , K.pending = M.keysSet (pendingRestore s)
        }
    change <- case prepare before of
        Left problem -> io $ do
            let rejected = RejectedEdit problem
            logTS (displayException rejected)
            throwIO rejected
        Right valid -> pure valid
    let ws = K.destination change
        retry = case refresh of
            Retry wr r -> Just (wr, r)
            _ -> Nothing
    modify $ \s -> s
        { windowset = ws
        , learnedAffinity = updateAffinities ws (learnedAffinity s)
        , lastOnRole = M.union (visibleRoles (screenRoles s) ws) (lastOnRole s)
        , nativeFloats = K.retainedNative change
        }
    plan <- K.projectWithMoves moving retry tryLayout change
    forM_ (K.rejected plan) $ \(screen, problem) -> io $ logTS $
        "Layout failed on " ++ show screen ++ ". " ++ K.explainLayoutFault problem
        ++ " Showing the focused tile in full for this pass. Check your layout hook."
    modify $ \s -> s { windowset = K.result plan }
    applyPlan refresh (W.screen (W.current (K.desktop before))) plan
    notifySnapshot WindowSnapshot
    maybeSaveState

-- The enclosing event's catchM restores the previous state. Stop here
-- so a caller cannot continue an action that depended on a rejected edit.
newtype RejectedEdit = RejectedEdit K.Problem deriving Show

instance Exception RejectedEdit where
    displayException (RejectedEdit why) =
        "Could not apply this window change. " ++ K.explainProblem why
        ++ " No display plan was sent. Check the workspace and layout configuration."

-- | Force the bounded part of an untrusted layout answer while catchM can
-- still isolate that screen. The kernel consumes at most one item beyond
-- the number of available tiles, even if a layout returns an infinite list.
tryLayout :: WindowSpace -> Rectangle -> M (Maybe (K.LayoutResult (Layout WindowRef)))
tryLayout workspace area = userCode $ do
    answer@(tiles, update) <- runLayout workspace area
    let limit = 1 + length (W.integrate' (W.stack workspace))
        forceTiles 0 _ = ()
        forceTiles _ [] = ()
        forceTiles n ((w, r):xs) = w `seq` r `seq` forceTiles (n - 1) xs
        forceLayout (Layout l) = l `seq` ()
    io $ evaluate (forceTiles limit tiles `seq` maybe () forceLayout update `seq` answer)

-- | Cover the destination, then park the windows that left. Raising can
-- change an application's key window, so focus must always come last.
applyPlan :: Refresh -> ScreenId -> K.Plan (Layout WindowRef) -> M ()
applyPlan refresh previous plan = do
    repairs <- gets (retainRepairs (M.union (K.positions plan) (K.moving plan)) . frameRepairs)
    let planned = K.assignments (K.frames plan)
        -- A full layout can change any target. For an unchanged one,
        -- only its own repair may spend another attempt or replace its
        -- pending readback. User actions still get the complete plan.
        frames = case refresh of
            Retry cause _ -> [p | p@(w,_) <- planned, w == cause || M.notMember (wrWindowId w) repairs]
            _ -> planned
        ws = K.result plan
        target = K.visibleFocus ws (K.visible plan)
    debug <- io (isJust <$> lookupEnv "MCMONAD_DEBUG")
    when debug $ io $ do
        logTS $ "WINDOWS: visible=" ++ show (S.size (K.visible plan))
            ++ " raise=" ++ show (map wrWindowId (K.raise plan))
            ++ " park=" ++ show (map wrWindowId (K.park plan))
        logTS $ "FRAMES: " ++ show [(wrWindowId w, r) | (w,r) <- frames]
    sendBatch SetFrames (map toFrameAssignment frames)
    sendBatch ShowWindows (K.raise plan)
    sendBatch HideWindows (K.park plan)
    forM_ (K.focus plan) $ \w -> sendToCore (FocusWindow (wrWindowId w) (wrPid w))

    now <- io getCurrentTime
    when (K.movedFocus plan) (modify supersedeFocus)
    when (isNothing (W.peek ws)) $
        modify $ \s -> s { emptyWorkspaceGuardUntil = Just (armEmptyWorkspaceGuard now) }
    modify $ \s -> s
        { windowRects = K.positions plan
        , movingNatives = M.keysSet (K.moving plan)
        , frameRepairs = repairs
        , mapped = K.visible plan
        , focusIntent = armingIntent now (K.settling plan) target
        }

    notifySnapshot Indicator
    warp <- gets warpOnSwitch
    ffm <- gets focusFollows
    case K.warp plan of
        Just (x,y) | warp -> sendToCore (WarpMouse x y)
        _ | Follow <- refresh, previous /= W.screen (W.current ws), warp || ffm -> warpToFocus
        _ -> pure ()

sendBatch :: ([a] -> Command) -> [a] -> M ()
sendBatch command items = unless (null items) (sendToCore (command items))

-- | Fall back to the screen centre on an empty workspace or a native float.
warpToFocus :: M ()
warpToFocus = do
    ws <- gets windowset
    rects <- gets windowRects
    let screen = screenRect (W.screenDetail (W.current ws))
        Rectangle x y w h = fromMaybe screen (W.peek ws >>= (`M.lookup` rects))
    sendToCore (WarpMouse (x + w / 2) (y + h / 2))

-- | Cancel both a scheduled workspace check and any check already sent.
-- Explicit user queries (such as close) keep their own tickets.
supersedeFocus :: MState -> MState
supersedeFocus s = s { pendingWorkspaceFocus = Nothing, emptyWorkspaceGuardUntil = Nothing
                     , focusEpoch = focusEpoch s + 1 }

-- | Space transitions can silently unpark every hidden window. Reassert
-- the whole hidden set on the next signal. Swift skips unchanged AX writes.
reassertHiddenWindows :: M ()
reassertHiddenWindows = do
    toHide <- gets $ \s -> K.hiddenWindows (sticky s) (windowset s)
        ++ filter (`S.notMember` mapped s) (visibleScreenWindows (windowset s))
    sendBatch HideWindows toHide

onDisplay :: WindowSet -> Rectangle -> Bool
onDisplay ws = not . frameIsParked (map (screenRect . W.screenDetail) (W.screens ws))

-- A completed move, a manual drop and a live native position all end
-- the previous request. Only an app-owned float records the new frame.
acceptFrame :: WindowRef -> Rectangle -> M ()
acceptFrame w rect = do
    let wid = wrWindowId w
    prior <- gets (M.lookup wid . frameRepairs)
    modify $ \s -> s
        { nativeFloats = M.adjust (const rect) w (nativeFloats s)
        , movingNatives = S.delete w (movingNatives s)
        , frameRepairs = M.delete wid (frameRepairs s) }
    forM_ prior $ \r -> do
        let settled = frPid r == wrPid w && repairStep (frWant r) rect (frAttempts r) == RepairForget
            outcome = if settled then " settled after " else " superseded after "
        io $ logTS $ "REPAIR: " ++ show wid ++ outcome ++ show (frAttempts r) ++ " attempt(s)"

-- | Ignore stale readbacks and retry a refused move through a full
-- layout pass. A lone frame command can fail while an app changes screens.
repairFrame :: Word32 -> Int32 -> Rectangle -> Rectangle -> M ()
repairFrame wid pid want actual = do
    -- Swift rereads a defied frame after a grace period. A newer plan can
    -- have parked the window, reused its id or replaced the target by then.
    s <- get
    let wr = WindowRef wid pid
        ws = windowset s
        native = S.member wr (movingNatives s)
        targets = if native then nativeFloats s else windowRects s
        prior = M.lookup wid (frameRepairs s)
        attempts = maybe 0 frAttempts prior
        remember entry = modify $ \st -> st { frameRepairs = M.insert wid entry (frameRepairs st) }
    when (M.lookup wr targets == Just want) $
        case repairStep want actual attempts of
            -- A live notification or a delayed readback may arrive first.
            -- On its destination display the popup owns its actual frame.
            _ | native, onDisplay ws actual, Nothing <- crossedScreenTag wr actual ws ->
                acceptFrame wr actual
            RepairForget -> acceptFrame wr want
            RepairDone -> forM_ (prior >>= exhaustRepair) $ \refused -> do
                remember refused
                io $ logTS $ "REPAIR: window " ++ show wid ++ " of pid " ++ show pid
                    ++ " still differs after " ++ show attempts ++ " retries. Requested " ++ show want
                    ++ ", observed " ++ show actual ++ ". No more retries for this target."
                    ++ " If the tile is too small, widen it or switch to Full."
            RepairResend -> do
                io $ logTS $ "REPAIR: re-sending frame for " ++ show wid
                remember (FrameRepair pid want (attempts + 1))
                syncWindows (Retry wr want) (K.transition id)

-- | Convert a (WindowRef, Rectangle) pair to a FrameAssignment.
toFrameAssignment :: (WindowRef, Rectangle) -> FrameAssignment
toFrameAssignment (wr, rect) = FrameAssignment (wrWindowId wr) (wrPid wr) rect

-- | Relayout only if the current layout handled the message.
sendMessage :: Message a => a -> M ()
sendMessage = sendLayoutMessage (windows id)

-- | Batch messages before a single explicit relayout.
sendMessageWithNoRefresh :: Message a => a -> M ()
sendMessageWithNoRefresh = sendLayoutMessage (pure ())

sendLayoutMessage :: Message a => M () -> a -> M ()
sendLayoutMessage refresh message = do
    screen <- gets (W.current . windowset)
    let workspace = W.workspace screen
    answer <- userCodeDef Nothing $ handleMessage (W.layout workspace) (someMessage message)
    forM_ answer $ \layout -> do
        let updated = screen { W.workspace = workspace { W.layout = layout } }
        modify $ \s -> s { windowset = (windowset s) { W.current = updated } }
        refresh
