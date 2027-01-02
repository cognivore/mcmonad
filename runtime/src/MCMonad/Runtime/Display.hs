-- | Interpret the kernel's display plans. Every relayout, including repairs
-- and layout messages, goes through the same checked transition.
module MCMonad.Runtime.Display
    ( windows, initialLayout, reassertLayout, reassertHiddenWindows, repairFrame, supersedeFocus
    , sendMessage, sendMessageWithNoRefresh
    ) where

import Control.Exception (Exception(..), evaluate, throwIO)
import Control.Monad (forM_, unless, when)
import Data.Int (Int32)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust, isNothing)
import qualified Data.Set as S
import Data.Time.Clock (getCurrentTime)
import Data.Word (Word32)
import System.Environment (lookupEnv)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (Command(..), FrameAssignment(..), sendToCore)
import qualified MCMonad.Kernel as K
import MCMonad.Kernel.Affinity (visibleRoles)
import MCMonad.Kernel.Geometry (RepairStep(..), repairStep, retainRepairs, exhaustRepair)
import MCMonad.Runtime.StateFile (maybeSaveState)

-- | Apply one edit, then interpret a complete display plan. The user's
-- layout sees the new workspace and any sticky moves before it runs.
windows :: (WindowSet -> WindowSet) -> M ()
windows edit = syncWindows Nothing (K.transition edit)

initialLayout :: M ()
initialLayout = syncWindows Nothing K.initialLayout

reassertLayout :: M ()
reassertLayout = syncWindows Nothing K.reassertLayout

-- A repair can repeat one in-flight native move. Other native windows keep
-- the positions and sizes chosen by their applications.
syncWindows :: Maybe (WindowRef, Rectangle)
            -> (K.Snapshot (Layout WindowRef) -> Either K.Problem (K.Transition (Layout WindowRef)))
            -> M ()
syncWindows retry prepare = do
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
    applyPlan plan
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
applyPlan :: K.Plan (Layout WindowRef) -> M ()
applyPlan plan = do
    let frames = K.assignments (K.frames plan)
        ws = K.result plan
        target = K.visibleFocus ws (K.visible plan)
    debug <- io (isJust <$> lookupEnv "MCMONAD_DEBUG")
    when debug $ io $ do
        logTS $ "WINDOWS: visible=" ++ show (S.size (K.visible plan))
            ++ " raise=" ++ show (map wrWindowId (K.raise plan))
            ++ " park=" ++ show (map wrWindowId (K.park plan))
        logTS $ "FRAMES: " ++ show [(wrWindowId w, r) | (w,r) <- frames]
    unless (null frames) $
        sendToCore (SetFrames (map toFrameAssignment frames))
    unless (null (K.raise plan)) $
        sendToCore (ShowWindows (K.raise plan))
    unless (null (K.park plan)) $
        sendToCore (HideWindows (K.park plan))
    forM_ (K.focus plan) $ \w -> sendToCore (FocusWindow (wrWindowId w) (wrPid w))

    now <- io getCurrentTime
    when (K.movedFocus plan) (modify supersedeFocus)
    when (isNothing (W.peek ws)) $
        modify $ \s -> s { emptyWorkspaceGuardUntil = Just (armEmptyWorkspaceGuard now) }
    modify $ \s -> s
        { windowRects = K.positions plan
        , movingNatives = M.keysSet (K.moving plan)
        , frameRepairs = retainRepairs (M.union (K.positions plan) (K.moving plan)) (frameRepairs s)
        , mapped = K.visible plan
        , focusIntent = armingIntent now (K.settling plan) target
        }

    notifySnapshot Indicator
    warp <- gets warpOnSwitch
    when warp $ forM_ (K.warp plan) (sendToCore . uncurry WarpMouse)

-- | Cancel both a scheduled workspace check and any check already sent.
-- Explicit user queries (such as close) keep their own tickets.
supersedeFocus :: MState -> MState
supersedeFocus s = s { pendingWorkspaceFocus = Nothing, emptyWorkspaceGuardUntil = Nothing
                     , focusEpoch = focusEpoch s + 1 }

-- | Space transitions can silently unpark every hidden window. Reassert
-- the whole hidden set on the next signal. Swift skips unchanged AX writes.
reassertHiddenWindows :: M ()
reassertHiddenWindows = do
    ws <- gets windowset
    stickySet <- gets sticky
    shown <- gets mapped
    let toHide = K.hiddenWindows stickySet ws ++ filter (`S.notMember` shown) (visibleScreenWindows ws)
    unless (null toHide) $ sendToCore (HideWindows toHide)

-- | Ignore stale readbacks and retry a refused move through a full
-- layout pass. A lone frame command can fail while an app changes screens.
repairFrame :: Word32 -> Int32 -> Rectangle -> Rectangle -> M ()
repairFrame wid pid want actual = do
    -- Swift rereads a defied frame after a grace period. A newer plan can
    -- have parked the window, reused its id or replaced the target by then.
    let wr = WindowRef wid pid
    current <- gets $ \s -> M.lookup wr $
        if S.member wr (movingNatives s) then nativeFloats s else windowRects s
    when (current == Just want) $ do
        prior <- gets (M.lookup wid . frameRepairs)
        let attempts = maybe 0 frAttempts prior
            remember entry = modify $ \s -> s { frameRepairs = M.insert wid entry (frameRepairs s) }
        case repairStep want actual attempts of
            RepairForget -> do
                modify $ \s -> s { frameRepairs = M.delete wid (frameRepairs s) }
                when (attempts > 0) $ io $ logTS $
                    "REPAIR: " ++ show wid ++ " settled after " ++ show attempts ++ " attempt(s)"
            RepairDone -> forM_ (prior >>= exhaustRepair) $ \refused -> do
                remember refused
                io $ logTS $ "REPAIR: window " ++ show wid ++ " of pid " ++ show pid
                    ++ " still differs after " ++ show attempts ++ " retries. Requested " ++ show want
                    ++ ", observed " ++ show actual ++ ". No more retries for this target."
                    ++ " If the tile is too small, widen it or switch to Full."
            RepairResend -> do
                io $ logTS $ "REPAIR: re-sending frame for " ++ show wid
                remember (FrameRepair pid want (attempts + 1))
                syncWindows (Just (wr, want)) (K.transition id)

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
