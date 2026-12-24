{-# LANGUAGE OverloadedStrings #-}

module MCMonad.Operations
    ( -- * Core state transition
      windows
      -- * Viewing workspaces by learnedAffinity
    , viewWorkspace
    , focusWindowAnywhere
    , warpToFocus
    , reassertHiddenWindows
    , repairFrame
    , RepairStep(..)
    , repairStep
    , maxRepairAttempts
    , frameIsParked
    , nativeFrameOn
    , parkRetry
    , maxParkRetries
    , attributeIgnoredWindows
      -- * Window lifecycle
    , manage
    , manageSilent
    , restorePlacement
    , forgetPending
    , unmanage
    , replaceWindowIdentity
    , handleManagedReplacement
    , unmanagedOriginTTL
    , reclaimOriginTTL
    , reclaimOriginCap
    , pruneReclaims
    , freshReclaim
    , chooseOriginTag
    , placeManaged
    , windowsToPark
    , raiseOrder
    , stillNative
      -- * Overlay snapshot
    , buildOverlaySnapshot
    , pushOverlaySnapshot
      -- * Layout messages
    , sendMessage
    , sendMessageWithNoRefresh
      -- * Window actions
    , kill
    , queryFocusedWindow
    , withFocused
    , reveal
    , setFocus
    , jumpToActiveWindow
    , showWindowPicker
    , showSpotlight
      -- * Launching programs
    , spawn
      -- * Restart
    , restart
    , recompile
      -- * Timers
    , pushTimers
    , syncTimers
    , nowEpoch
      -- * Timer activity journal
    , journalStarted
    , journalSnoozed
    , journalFired
    , journalCancelled
    , journalDismissed
    , journalJumped
      -- * State persistence
    , currentSnapshot
    , saveStateIO
    , loadExtrasIO
    , keepStateCopy
    , maybeSaveState
    , loadStateIO
    , pidAlive
    , getConfigDir
    , getStateFile
      -- * Screens
    , screenWorkspace
    , rescreen
    , reassignScreens
      -- * Utilities
    , whenJust
    , findScreenForWindow
    , screenAt
    , rectOverlapArea
    , crossedScreenTag
    ) where

import Control.Applicative ((<|>))
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, catch)
import Control.Monad (forM, guard, void, unless, when)
import Data.Aeson ((.=))
import qualified Data.Aeson as Aeson
import Data.Aeson.Types (Pair)
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (atomicModifyIORef', readIORef, writeIORef)
import Data.Int (Int32)
import Data.List (find, maximumBy, minimumBy, sortBy)
import Data.Word (Word32)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Monoid (Endo(..))
import Data.Ord (Down(..), comparing)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import System.Directory (copyFile, doesDirectoryExist, doesFileExist, removeFile, getHomeDirectory, createDirectoryIfMissing)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), takeDirectory)
import System.IO (readFile')
import System.IO.Unsafe (unsafePerformIO)
import System.IO.Error (isDoesNotExistError, isPermissionError)
import System.Info (arch, os)
import qualified System.Posix.Files as Posix
import System.Posix.Process (executeFile)
import System.Posix.Signals (nullSignal, signalProcess)

import MCMonad.Affinity (focusByRole, placeForRoles, viewByRole)
import System.Process (createProcess, shell, readProcessWithExitCode, CreateProcess(..))
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC
import MCMonad.ManageHook (ManageHook, runManageHook)
import MCMonad.Persistence
    ( SerialState(..), persistenceVersion, windowSetToSerial
    , mergePending, placementOf, placePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras, snapshotLayouts
    )

-- ---------------------------------------------------------------------------
-- The windows function
--
-- This is the single point of truth for all state transitions. Same
-- architecture as xmonad's Operations.windows:
--
--   1. Apply the pure WindowSet transformation
--   2. Hide windows that are no longer visible
--   3. Show windows that became visible
--   4. Run layouts for each visible screen
--   5. Resolve floating window positions
--   6. Send frame assignments to the Swift daemon
--   7. Send focus command
--   8. Update the mapped set

-- | Apply a pure transformation to the 'WindowSet', then synchronise
-- all visible state with the Swift daemon.
windows :: (WindowSet -> WindowSet) -> M ()
windows = syncWindows Nothing

-- A repair may need to repeat a native move that is normally sent once.
syncWindows :: Maybe (WindowRef, Rectangle) -> (WindowSet -> WindowSet) -> M ()
syncWindows retry f = do
    old <- gets windowset
    stickySet <- gets sticky

    -- Record which screen each sticky window is on BEFORE the transformation,
    -- so we can keep them on the same screen after workspace switches.
    let stickyScreenMap = if S.null stickySet then M.empty else M.fromList
            [ (w, W.screen scr)
            | w <- S.toList stickySet
            , Just tag <- [W.findTag w old]
            , scr <- W.current old : W.visible old
            , W.tag (W.workspace scr) == tag
            ]

    let ws = f old

    -- 1. Update state immediately + learnedAffinity bookkeeping
    modify $ \s -> s { windowset = ws
                     , learnedAffinity = updateAffinities ws (learnedAffinity s) }

    -- 1a. Remember which workspace each role's screen shows, so a screen
    -- that goes away and comes back gets its workspace back.
    roles <- gets screenRoles
    modify $ \s -> s { lastOnRole = M.union
        (M.fromList [ (r, W.tag (W.workspace scr))
                    | scr <- W.current ws : W.visible ws
                    , Just r <- [M.lookup (W.screen scr) roles] ])
        (lastOnRole s) }

    -- 1b. Sticky: keep sticky windows on their original screen.
    -- Sticky windows must be floating (same as Sway). When the workspace
    -- a sticky window was on goes hidden, shift it to whatever workspace
    -- is now on that screen. Preserve focus if a sticky window was focused.
    unless (S.null stickySet) $ do
        ws' <- gets windowset
        let screenToTag = M.fromList
                [ (W.screen scr, W.tag (W.workspace scr))
                | scr <- W.current ws' : W.visible ws'
                ]
            ws'' = S.foldl' (\acc w ->
                case W.findTag w acc of
                    Just tag
                        -- Window's workspace is still visible: leave it
                        | any ((== tag) . W.tag . W.workspace)
                              (W.current acc : W.visible acc) -> acc
                        -- Workspace went hidden: move to same screen's new workspace
                        | otherwise ->
                            case M.lookup w stickyScreenMap >>= \sid -> M.lookup sid screenToTag of
                                Just targetTag -> W.shiftWin targetTag w acc
                                Nothing -> acc  -- screen gone (unplugged), leave hidden
                    Nothing -> acc
                ) ws' stickySet
            -- Preserve focus: if the old focus was a sticky window, re-focus it
            ws''' = case W.peek old of
                Just w | S.member w stickySet, W.member w ws'' ->
                    W.focusWindow w ws''
                _ -> ws''
        modify $ \s -> s { windowset = ws''' }

    -- Recompute visibility AFTER sticky adjustments
    currentAfterSticky <- gets windowset

    -- 1c. A window that stopped floating has a layout's frame now, not
    -- one of its own.
    modify $ \s -> s { nativeFloats =
        stillNative currentAfterSticky (pendingRestore s) (nativeFloats s) }
    natives <- gets nativeFloats
    let oldVisible = allVisibleWindows old
        newVisible = allVisibleWindows currentAfterSticky

    conn <- asks connection
    prevMapped <- gets mapped

    -- 2. Work out which windows should no longer be visible —
    --    declaratively, across ALL workspaces, not just the ones that were
    --    visible last cycle. A window parked on a hidden workspace that
    --    drifted back on-screen (a prior off-screen clamp, or an app
    --    re-asserting its own position) is therefore re-parked on the next
    --    switch, instead of being remembered as "already hidden" forever
    --    (the bug behind the stuck background). Never hide sticky windows.
    --    Only fire when the visible set actually changed, so pure
    --    focus-follows-mouse churn doesn't re-issue hides on every event.
    --    Sent later, in step 6, after the new frames.
    let visibleSet = S.fromList newVisible
        visibleChanged = visibleSet /= prevMapped
        toHide = filter (\w -> w `notElem` newVisible && not (S.member w stickySet))
                        (allManagedWindows currentAfterSticky)
    io $ logTS $ "WINDOWS: visibleChanged=" ++ show visibleChanged
        ++ " newVisible=" ++ show (length newVisible)
        ++ " toHide=" ++ show (map wrWindowId toHide)

    -- 3. Show windows that became visible
    let toShow = filter (`notElem` oldVisible) newVisible

    -- 4. Run layouts for each visible screen. Lay out
    --    'currentAfterSticky', not the raw @f old@: step 1b may have
    --    shifted sticky windows onto the workspaces now displayed, and
    --    laying out the pre-sticky value would compute frames for a
    --    stack the state no longer has.
    allRects <- fmap concat $ forM (screensOf currentAfterSticky) $ \scr -> do
        currentWS <- gets windowset
        let wsp  = W.workspace scr
            tag  = W.tag wsp
            rect = screenRect (W.screenDetail scr)
        case W.stack wsp of
            Nothing -> return []
            Just st -> do
                -- Filter out floating windows from the tiled layout
                let isTiled w = not (M.member w (W.floating currentWS))
                    tiledStack = W.filter isTiled st
                case tiledStack of
                    Nothing -> return []
                    Just t  -> do
                        (rects, ml') <- runLayout (wsp { W.stack = Just t }) rect
                        -- Update layout in the WindowSet if it changed
                        whenJust ml' $ \l' -> modify $ \s ->
                            let wset = windowset s
                                updateWsp w
                                    | W.tag w == tag = w { W.layout = l' }
                                    | otherwise      = w
                                updateScr sc = sc { W.workspace = updateWsp (W.workspace sc) }
                            in s { windowset = wset
                                { W.current = updateScr (W.current wset)
                                , W.visible = map updateScr (W.visible wset)
                                } }
                        return rects

    -- 4b. A layout can leave some stack members without a rect (e.g.
    --     'Full' only lays out the focused window). Step 2's 'toHide'
    --     won't catch those: it only tracks workspace-level visibility,
    --     not per-window layout coverage. Left alone, such a window
    --     just keeps its last frame — a stale ghost that can surface
    --     on screen behind whatever's focused now. Park any such
    --     window every pass, same as hidden-workspace windows. Not
    --     gated on 'visibleChanged' (unlike step 2): who's orphaned can
    --     change on every focus move even with the visible set
    --     unchanged, and re-parking an already-parked window is a
    --     cheap no-op on the daemon side.
    let laidOutWindows = S.fromList (map fst allRects)
        orphaned = filter (\w -> w `elem` newVisible
                              && not (S.member w laidOutWindows)
                              && not (M.member w (W.floating currentAfterSticky)))
                          (allManagedWindows currentAfterSticky)

    -- 5. A native float is placed only on show or a change of display.
    --    Both displays can be visible through a shift. In that case
    --    'toShow' alone would leave the window on its old screen.
    currentWS <- gets windowset
    moving <- gets movingNatives
    let floatRects = filter (\(w, _) -> not (M.member w natives)) (resolveFloating currentWS)
        placements =
            [ (w, saved, nativeFrameOn currentWS (screenRect (W.screenDetail scr)) saved)
            | scr <- screensOf currentWS
            , w <- W.integrate' (W.stack (W.workspace scr))
            , Just saved <- [M.lookup w natives] ]
        inFlight = S.fromList
            [w | (w, saved, target) <- placements, saved /= target || S.member w moving]
        restoredNatives =
            [ (w, target) | (w, saved, target) <- placements
            , S.notMember w prevMapped || saved /= target
              || (S.member w moving && retry == Just (w, target)) ]
    modify $ \s -> s { nativeFloats = M.union (M.fromList restoredNatives) natives
                     , movingNatives = inFlight }

    -- 6. Send frame assignments, then show/hide. Placing (and raising)
    --    the incoming windows before parking the outgoing ones avoids a
    --    gap where neither covers the screen.
    let allPositions = allRects ++ floatRects
        frames = map toFrameAssignment (allPositions ++ restoredNatives)
    io $ logTS $ "FRAMES: " ++ show [(wrWindowId w, rect_x r, rect_y r, rect_w r, rect_h r) | (w, r) <- allPositions]
    unless (null frames) $ do
        -- A genuinely new target frame for a window voids its earlier
        -- repair count. Re-sending the *same* target (because a sibling
        -- window's repair triggered this full relayout, not a new
        -- decision for this window) must not reset it -- otherwise two
        -- windows that are each individually off-target can keep
        -- clearing each other's attempt count on every pass and never
        -- reach 'maxRepairAttempts'.
        reps <- gets frameRepairs
        let stillSameTarget fa = (frWant <$> M.lookup (faWindowId fa) reps) == Just (faFrame fa)
            toClear = [faWindowId fa | fa <- frames, not (stillSameTarget fa)]
        modify $ \s -> s { frameRepairs = foldr M.delete (frameRepairs s) toClear }
        io $ sendCommand conn (SetFrames frames)

    let toRaise = raiseOrder (M.keysSet (W.floating currentAfterSticky)) toShow newVisible
    unless (null toRaise) $
        io $ sendCommand conn (ShowWindows (map wrWindowId toRaise))

    let toHideAll = windowsToPark visibleChanged toHide orphaned
    unless (null toHideAll) $
        io $ sendCommand conn (HideWindows (map wrWindowId toHideAll))

    -- 6b. Store window positions for directional focus navigation
    modify $ \s -> s { windowRects = M.fromList allPositions }

    -- 7. Focus the top window (if focus changed, or windows were just
    --    raised) and arm
    --    'focusIntent' so the event-handler path treats mcmonad's
    --    StackSet as the source of truth for focus state until macOS
    --    settles — see the 'FocusIntent' note in 'MCMonad.Core'. We
    --    overwrite 'focusIntent' unconditionally: a 'Just newFocus' arms
    --    fresh suppression for the new target; a 'Nothing' (empty
    --    workspace) correctly clears any stale arming from a prior
    --    transition.
    currentWS' <- gets windowset
    let oldFocus = W.peek old
        newFocus = W.peek currentWS'
    when (newFocus /= oldFocus || W.currentTag currentWS' /= W.currentTag old) $
        modify $ \s -> s { pendingWorkspaceFocus = Nothing
                         , emptyWorkspaceGuardUntil = Nothing }
    -- Also after any raise: raising a window makes it its application's
    -- key window, so bringing up a workspace on another screen that holds
    -- a second window of the focused application would otherwise leave the
    -- keyboard there while the StackSet focus has not moved.
    when (newFocus /= oldFocus || not (null toRaise)) $
        case newFocus of
            Just w  -> io $ sendCommand conn (FocusWindow (wrWindowId w) (wrPid w))
            Nothing -> return ()
    -- Leaving the current workspace empty -- whether this pass switched
    -- to one (whichever of 'viewWorkspace', 'W.view', 'W.greedyView',
    -- etc. a hotkey binding used to get here, they all funnel through
    -- this one 'windows' primitive) or closed its last window -- arms
    -- 'emptyWorkspaceGuardUntil'. Either way, a launching app's handoff
    -- can bounce 'FrontAppChanged' back onto the previous workspace (see
    -- 'MCMonad.Main.handleFrontAppChanged'/'MCMonad.Main.confirmFrontAppChange').
    when (isNothing newFocus) $ do
        nowGuard <- io getCurrentTime
        modify $ \s -> s { emptyWorkspaceGuardUntil = Just (armEmptyWorkspaceGuard nowGuard) }
    -- Arm suppression against every window we just wrote a frame for, not
    -- only 'newFocus'. This pass moved windows on *both* monitors, and the
    -- AX echoes from the secondary monitor's writes must not be mistaken
    -- for the user looking over there (see 'FocusIntent'/'fiSettling').
    -- The timestamp bounds how long those echoes are believed to be ours.
    nowArm <- io getCurrentTime
    modify $ \s -> s
        { focusIntent = armingIntent nowArm (S.fromList newVisible `S.union` S.fromList toHide) newFocus }

    -- 8. Send workspace indicator update (with mode indicator)
    mode <- gets inputMode
    let currentTag = W.tag . W.workspace . W.current $ currentWS'
        indicator = if mode /= "default"
                    then currentTag ++ " \x2020"  -- † dagger for non-default mode
                    else currentTag
    io $ sendCommand conn (SetWorkspaceIndicator indicator)

    -- 9. Warp mouse to center of focused window when screen/workspace changed
    doWarp <- gets warpOnSwitch
    when doWarp $ do
        let oldScreen = W.screen (W.current old)
            newScreen = W.screen (W.current currentWS')
            oldTag = W.tag (W.workspace (W.current old))
            newTag = W.tag (W.workspace (W.current currentWS'))
        when (oldScreen /= newScreen || oldTag /= newTag) $
            case newFocus of
                Just w -> case lookup w allPositions of
                    Just (Rectangle rx ry rw rh) ->
                        io $ sendCommand conn (WarpMouse (rx + rw / 2) (ry + rh / 2))
                    Nothing -> return ()
                Nothing -> return ()

    -- 10. Update mapped set
    modify $ \s -> s { mapped = visibleSet }

    -- 10b. Push overlay/menu snapshot to mcmonad-core. Carries the
    --      full workspace tree (visible + hidden), each window's
    --      metadata, the focus indicator, and the current debug
    --      overlay flag. mcmonad-core caches it for the menubar
    --      dropdown and — if debug is on — repaints the overlay
    --      from it.
    snap <- buildOverlaySnapshot
    io $ sendCommand conn (SetOverlayState snap)

    -- 11. Persist state so a later restart can restore it.
    --     Throttled to once per 'saveThrottleSeconds': bursts of
    --     focus-follows-mouse or rapid keypresses shouldn't fan
    --     out to a disk write per call. 'restart' bypasses this
    --     by calling 'saveStateIO' directly before 'exec'.
    --     Errors inside saveStateIO are caught and logged, so a
    --     transient disk hiccup never reaches the event loop.
    maybeSaveState

-- | Persist the current state, at most once per 'saveThrottleSeconds'.
--
-- Called at the end of 'windows', and also from the focus-resolution
-- path in "MCMonad.Main", which mutates the windowset directly (a
-- focus change across already-displayed workspaces moves no frames, so
-- it deliberately skips the whole 'windows' cycle — but it *does*
-- change which workspace is current, and that has to survive a
-- restart).
--
-- A throttled call is deferred, not dropped: the snapshot is mirrored
-- into 'latestSnapshot' on every call and, when the write is skipped,
-- a one-shot flush of that mirror is scheduled for when the throttle
-- window ends. Before this, the second of two state changes inside
-- 250ms stayed unwritten until the next unrelated change — and a
-- deploy-restart in that gap lost it. The same mirror is what the
-- exit path in "MCMonad.Main" writes.
maybeSaveState :: M ()
maybeSaveState = do
    snap <- currentSnapshot
    ref <- asks latestSnapshot
    armed <- asks saveArmed
    io $ writeIORef ref (Just snap)
    now <- io getCurrentTime
    last' <- gets lastSaveAt
    let due = case last' of
            Nothing -> True
            Just t  -> diffUTCTime now t >= saveThrottleSeconds
    if due
        then do
            modify $ \s -> s { lastSaveAt = Just now }
            io $ saveStateIO snap
        else io $ do
            alreadyArmed <- atomicModifyIORef' armed (\a -> (True, a))
            unless alreadyArmed $ void $ forkIO $ do
                threadDelay (round (saveThrottleSeconds * 1000000))
                writeIORef armed False
                readIORef ref >>= mapM_ saveStateIO

-- | Maximum frequency for 'windows'-driven persistence writes. The
-- 'restart' path bypasses this — the final snapshot before Mod-q's
-- 'exec' is always written immediately.
saveThrottleSeconds :: NominalDiffTime
saveThrottleSeconds = 0.25

-- | Every screen that is currently displaying a workspace: the focused
-- one first, then the secondary monitors.
screensOf :: W.StackSet i l a sid sd -> [W.Screen i l a sid sd]
screensOf ws = W.current ws : W.visible ws

-- | All windows visible on any screen (current + visible), including
-- floating windows.
allVisibleWindows :: WindowSet -> [WindowRef]
allVisibleWindows ws =
    concatMap (W.integrate' . W.stack . W.workspace) (screensOf ws)

-- | Every managed window across all workspaces — current, visible, and
-- hidden. Used to hide declaratively: anything here that is not in
-- 'allVisibleWindows' should be parked off-screen.
allManagedWindows :: WindowSet -> [WindowRef]
allManagedWindows ws =
    concatMap (W.integrate' . W.stack)
              (map W.workspace (W.current ws : W.visible ws) ++ W.hidden ws)

-- | Re-send the park command for every managed window that should not be
-- on screen. macOS un-parks hidden windows in bulk during native-fullscreen
-- Space transitions: each corner-parked window is silently re-constrained
-- fully on-screen at (screenRight - width, menubar bottom), with no
-- per-window move event for the sweep itself — the "background flood" on
-- every workspace after a fullscreen round-trip. Since there is no event
-- for the sweep, the heal is declarative re-assertion from whatever
-- signals do arrive afterwards (front-app changes, a straggler's own
-- frame event). Safe to call liberally: mcmonad-core skips the AX write
-- for windows already at the park corner, so a re-assert where nothing
-- drifted costs one IPC message and a SkyLight read per hidden window.
reassertHiddenWindows :: M ()
reassertHiddenWindows = do
    ws <- gets windowset
    stickySet <- gets sticky
    let visible = allVisibleWindows ws
        toHide = filter (\w -> w `notElem` visible && not (S.member w stickySet))
                        (allManagedWindows ws)
    unless (null toHide) $ do
        conn <- asks connection
        io $ sendCommand conn (HideWindows (map wrWindowId toHide))

-- | How many times in one second a hidden window is parked again for
-- reporting itself on screen.
maxParkRetries :: Int
maxParkRetries = 5

-- | Whether to park the hidden windows again for one that has just reported
-- itself on screen, given how often that was done for it already: the new
-- count, or 'Nothing' to leave it.
--
-- Parking a window that cannot be moved makes it report its frame, and a
-- report is what a window is parked for. With a window in native
-- fullscreen that went round a hundred times a second for as long as the
-- fullscreen Space was showing. A window left alone here is parked again
-- by the next front-app change, screen change or workspace switch.
parkRetry :: UTCTime -> Maybe ParkRetries -> Maybe ParkRetries
parkRetry now asked = case asked of
    Just r | diffUTCTime now (prSince r) < 1 ->
        if prAsked r < maxParkRetries then Just r { prAsked = prAsked r + 1 } else Nothing
    _ -> Just (ParkRetries now 1)

-- | Is this frame parked: on every screen, what shows of it is at most a
-- two-point sliver in one dimension (or nothing)? This is the same rule
-- mcmonad-core applies (@isAlreadyParked@ in
-- @core\/Sources\/MCMonadCore\/IPC\/ParkGeometry.swift@), and the two have
-- to agree: the brain uses it to decide whether a hidden window has drifted
-- back on screen and needs re-parking, the core to decide whether a re-sent
-- park still needs a write. It says nothing about /which/ corner, because
-- the core picks whichever bottom corner hides the window best for the
-- current arrangement (left edge of a leftmost screen, right edge of a
-- rightmost one, and a one-point row on a neighbour for a screen with a
-- neighbour on each side).
frameIsParked :: [Rectangle] -> Rectangle -> Bool
frameIsParked screenRects r = all sliver screenRects
  where
    sliver sr = let (w, h) = overlapSides r sr in w <= 2 || h <= 2

-- | Decide what to do about a window whose frame is off the one we last
-- asked for. Called from a SetFrames readback ('WindowFrameDefied'), from
-- a grace-period re-read of the same readback that is still off target,
-- and from later frame-change events for a window still awaiting repair
-- — so a repair gets checked again whether or not the window ever
-- reports a frame change on its own.
--
-- A frame written while the window was still on another display can be
-- clamped or outright refused, and the app's own late correction is not
-- always reported. A lone single-window SetFrames for it doesn't reliably
-- take, the same way a full layout pass (e.g. the one triggered by raising
-- a different window) does, so the re-send goes through a full relayout
-- rather than a bespoke single-window command. This happens up to
-- 'maxRepairAttempts' times across this layout decision, so a window that
-- genuinely refuses cannot loop forever.
repairFrame :: Word32 -> Int32 -> Rectangle -> Rectangle -> M ()
repairFrame wid pid want actual = do
    reps <- gets frameRepairs
    let attempts = maybe 0 frAttempts (M.lookup wid reps)
        keep r = modify $ \s -> s { frameRepairs = M.insert wid r (frameRepairs s) }
    case repairStep want actual attempts of
        RepairForget -> do
            modify $ \s -> s { frameRepairs = M.delete wid (frameRepairs s) }
            when (attempts > 0) $
                io $ logTS $ "REPAIR: " ++ show wid ++ " settled after "
                           ++ show attempts ++ " attempt(s)"
        RepairDone ->
            io $ logTS $ "REPAIR: " ++ show wid ++ " still off after "
                       ++ show attempts ++ " attempt(s); giving up"
        RepairResend -> do
            io $ logTS $ "REPAIR: re-sending frame for " ++ show wid
            syncWindows (Just (WindowRef wid pid, want)) id
            -- 'windows' clears any tracking entry for a window it just sent
            -- a frame for, so the attempt count is kept *after* it runs,
            -- not before, or it would be wiped by the very call that
            -- records it.
            keep (FrameRepair pid want (attempts + 1))

-- | What to do with a window whose readback found it off its wanted frame.
data RepairStep
    = RepairForget   -- ^ position and size both match: the layout landed, drop the entry
    | RepairDone     -- ^ already re-sent the maximum number of times: leave it
    | RepairResend   -- ^ position and/or size are off: re-send the frame
    deriving (Eq, Show)

-- | How many times a frame is re-sent for a single layout decision before
-- a window that keeps refusing it is left alone.
maxRepairAttempts :: Int
maxRepairAttempts = 3

-- | The repair step for a wanted frame, the observed frame, and how many
-- times the frame has already been re-sent for this layout decision.
--
-- Position and size are treated symmetrically: a window can refuse a
-- cross-display position write outright, with no later event ever
-- correcting it, so a defiance of position alone has to be actively
-- re-sent the same as a defiance of size.
repairStep :: Rectangle -> Rectangle -> Int -> RepairStep
repairStep want actual attempts
    | sameSize && samePosition = RepairForget
    | attempts >= maxRepairAttempts = RepairDone
    | otherwise = RepairResend
  where
    samePosition = abs (rect_x want - rect_x actual) < 1.5
                && abs (rect_y want - rect_y actual) < 1.5
    sameSize = abs (rect_w want - rect_w actual) < 1.5
            && abs (rect_h want - rect_h actual) < 1.5

-- | Convert a (WindowRef, Rectangle) pair to a FrameAssignment.
toFrameAssignment :: (WindowRef, Rectangle) -> FrameAssignment
toFrameAssignment (wr, rect) = FrameAssignment (wrWindowId wr) (wrPid wr) rect

-- | Keep the application's size and the offset from its old display's
-- origin, clamping the offset if the destination is smaller. On the same
-- display, keep even a partly off-screen position the user chose. A saved
-- frame stranded off the display union after unplugging is brought back.
nativeFrameOn :: W.StackSet String l a ScreenId ScreenDetail -> Rectangle -> Rectangle -> Rectangle
nativeFrameOn ws dest r
    | source == dest && not (frameIsParked [source] r) = r
    | otherwise = r { rect_x = translate rect_x rect_w, rect_y = translate rect_y rect_h }
  where
    source = screenRect (W.screenDetail (screenAt r ws))
    translate pos size = pos dest + max 0 (min (size dest - size r) (pos r - pos source))

-- | Resolve floating window positions. Converts RationalRect (0..1 fractions)
-- to absolute screen coordinates based on the screen the window is on.
resolveFloating :: WindowSet -> [(WindowRef, Rectangle)]
resolveFloating ws =
    [ (w, absoluteRect)
    | (w, W.RationalRect rx ry rw rh) <- M.toList (W.floating ws)
    -- Only include floating windows that are visible on some screen
    , w `elem` allVisibleWindows ws
    , let screenR = findScreenForWindow w ws
          absoluteRect = Rectangle
              { rect_x = fromRational rx * rect_w screenR + rect_x screenR
              , rect_y = fromRational ry * rect_h screenR + rect_y screenR
              , rect_w = fromRational rw * rect_w screenR
              , rect_h = fromRational rh * rect_h screenR
              }
    ]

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
    screens = [ (W.screen s, screenRect (W.screenDetail s)) | s <- screensOf ws ]
    nearest = fst (minimumBy (comparing (\(_, r) -> originDist2 r target)) screens)
    homeOf fr = fst (maximumBy (comparing (\(_, r) -> rectOverlapArea fr r)) screens)
    originDist2 a b =
        (rect_x a - rect_x b) ^ (2 :: Int) + (rect_y a - rect_y b) ^ (2 :: Int)

-- | Per-axis extent of the overlap of two rects (0 where they don't meet).
overlapSides :: Rectangle -> Rectangle -> (Double, Double)
overlapSides a b = (axis rect_x rect_w, axis rect_y rect_h)
  where
    axis pos len = max 0 (min (pos a + len a) (pos b + len b) - max (pos a) (pos b))

-- | Area of the intersection of two rects (0 if they don't overlap).
rectOverlapArea :: Rectangle -> Rectangle -> Double
rectOverlapArea a b =
    let x1 = max (rect_x a) (rect_x b)
        y1 = max (rect_y a) (rect_y b)
        x2 = min (rect_x a + rect_w a) (rect_x b + rect_w b)
        y2 = min (rect_y a + rect_h a) (rect_y b + rect_h b)
    in max 0 (x2 - x1) * max 0 (y2 - y1)

-- | Find the screen rectangle for a given window. Falls back to the current
-- screen if the window is not found on any screen.
findScreenForWindow :: WindowRef -> WindowSet -> Rectangle
findScreenForWindow w ws =
    case find (windowOnScreen w) (W.current ws : W.visible ws) of
        Just scr -> screenRect (W.screenDetail scr)
        Nothing  -> screenRect (W.screenDetail (W.current ws))
  where
    windowOnScreen win scr =
        win `elem` W.integrate' (W.stack (W.workspace scr))

-- | The currently-displayed screen whose rect has the greatest overlap
-- with a given frame -- e.g. the landing position of a completed window
-- drag. Falls back to the current screen if the frame overlaps no
-- display (shouldn't normally happen: AppKit constrains window frames to
-- the display union).
screenAt :: Rectangle -> W.StackSet String l a ScreenId ScreenDetail
         -> W.Screen String l a ScreenId ScreenDetail
screenAt r ws = case sortBy (comparing (Down . overlapArea)) (screensOf ws) of
    (best:_) -> best
    []       -> W.current ws
  where
    overlapArea scr = rectOverlapArea r (screenRect (W.screenDetail scr))

-- | The workspace tag to reassign @wr@ to, if @rect@ (its new frame) lands
-- on a different screen than the workspace it's currently in -- e.g. a
-- drag that crossed screens. 'Nothing' if it's already on the right one
-- (including if @wr@ isn't a member of @ws@ at all), so callers can treat
-- it as "nothing to do" directly. Shared by every place a window's frame
-- can change out from under mcmonad's own bookkeeping: an Option-drag
-- ('MCMonad.Main' \/ @WindowDragCompleted@) and, for native floats, any
-- AX frame change at all ('MCMonad.Main' \/ @WindowFrameChanged@), since
-- those are real native windows a user can drag by their own title bar.
crossedScreenTag :: Eq a => a -> Rectangle -> W.StackSet String l a ScreenId ScreenDetail
                 -> Maybe String
crossedScreenTag wr rect ws = do
    cur <- W.findTag wr ws
    let dropTag = W.tag (W.workspace (screenAt rect ws))
    guard (cur /= dropTag)
    pure dropTag

-- ---------------------------------------------------------------------------
-- Window lifecycle

-- | How long a destroyed last-window's workspace stays authoritative for
-- the pid's next window (see 'unmanagedOrigin'). A native-fullscreen
-- session spans the whole destroy→recreate gap — Gecko kills the normal
-- window on ENTER and only recreates it on exit — so this must be hours,
-- not seconds. It is still bounded so a browser whose last window was
-- closed on workspace X today doesn't teleport a fresh window there
-- tomorrow.
unmanagedOriginTTL :: NominalDiffTime
unmanagedOriginTTL = 4 * 3600

-- | Upper bound on remembered destroy-origins; pathological churn of
-- single-window apps must not grow the map without limit.
unmanagedOriginCap :: Int
unmanagedOriginCap = 64

-- | Drop expired origin entries and enforce the size cap (newest kept).
pruneOrigins
    :: UTCTime
    -> M.Map Int32 (String, UTCTime)
    -> M.Map Int32 (String, UTCTime)
pruneOrigins now m
    | M.size fresh <= unmanagedOriginCap = fresh
    | otherwise = M.fromList
        . take unmanagedOriginCap
        . sortBy (comparing (Down . snd . snd))
        . M.toList $ fresh
  where
    fresh = M.filter (\(_, at) -> diffUTCTime now at <= unmanagedOriginTTL) m

-- | How long an exact window's workspace stays authoritative for a
-- re-offer of that same CGWindowID (see 'reclaimOrigin'). Short on
-- purpose: mcmonad-core's reconcile sweep runs every 2s, so a genuine
-- reclaim lands within one or two ticks, and keeping the window narrow
-- bounds the (already remote) chance that macOS recycles a CGWindowID
-- onto a stale entry.
reclaimOriginTTL :: NominalDiffTime
reclaimOriginTTL = 30

-- | Upper bound on remembered exact-window origins. Sized for "every
-- window on the desktop churned at once", which is what a fullscreen
-- Space transition can look like.
reclaimOriginCap :: Int
reclaimOriginCap = 256

-- | Which workspace does a window entering 'manage' belong on?
--
-- 'Nothing' means "no opinion" — the caller leaves it on the current
-- workspace, which is right for a genuinely new window.
--
-- This is an inference ("this app's last window died recently, so this is
-- probably its replacement") and deliberately only fires for
-- single-window apps. The same CGWindowID coming back is certain knowledge
-- and never gets this far: 'restorePlacement' answers for it first.
--
-- An entry is ignored once stale, and a tag that no longer exists
-- (the user renamed a workspace) is discarded rather than resurrected.
chooseOriginTag
    :: UTCTime
    -> [String]
    -> Int32
    -> M.Map Int32 (String, UTCTime)
    -> Maybe String
chooseOriginTag now liveTags pid origins = do
    (tag, at) <- M.lookup pid origins
    guard (diffUTCTime now at <= unmanagedOriginTTL && tag `elem` liveTags)
    return tag

-- | What was recorded of this exact window when it left management, if
-- that was recently enough to believe it is the same window back.
freshReclaim :: Ord w => UTCTime -> w -> M.Map w (a, UTCTime) -> Maybe a
freshReclaim now w reclaims = do
    (a, at) <- M.lookup w reclaims
    guard (diffUTCTime now at <= reclaimOriginTTL)
    return a

-- | Drop expired reclaim entries and enforce the size cap (newest kept).
pruneReclaims
    :: Ord w
    => UTCTime
    -> M.Map w (a, UTCTime)
    -> M.Map w (a, UTCTime)
pruneReclaims now m
    | M.size fresh <= reclaimOriginCap = fresh
    | otherwise = M.fromList
        . take reclaimOriginCap
        . sortBy (comparing (Down . snd . snd))
        . M.toList $ fresh
  where
    fresh = M.filter (\(_, at) -> diffUTCTime now at <= reclaimOriginTTL) m

-- | Insert a window, apply the manage hook's transform, then the
-- destroy/recreate route. The route runs last, so it wins when both apply;
-- with no origin it is 'id'.
--
-- A recognized origin also overrides a hook decision that would delete
-- the window outright (e.g. 'MCMonad.ManageHook.doIgnore'): an origin
-- means this isn't a window the hook is seeing for the first time, it's
-- one mcmonad already managed, continuing under a new identity, so a
-- rule meant for genuinely new windows must not be able to drop it. The
-- shiftWin route below can't undo that deletion on its own -- it's a
-- no-op on a window that isn't present -- so the reinsertion has to
-- happen before it runs.
placeManaged
    :: WindowRef
    -> Maybe String
    -> (W.StackSet String l WindowRef ScreenId ScreenDetail
        -> W.StackSet String l WindowRef ScreenId ScreenDetail)
    -> W.StackSet String l WindowRef ScreenId ScreenDetail
    -> W.StackSet String l WindowRef ScreenId ScreenDetail
placeManaged wr originTag transform ws =
    maybe id (`W.shiftWin` wr) originTag (reinstateIfDropped (transform (W.insertUp wr ws)))
  where
    reinstateIfDropped ws'
        | isJust originTag && not (W.member wr ws') = W.insertUp wr ws'
        | otherwise = ws'

-- | The windows to bring to the front after a pass, last on top, given
-- the floating windows, the windows that just came on screen and all
-- visible windows. Nothing is raised unless something came on screen:
-- raising on every pass moves keyboard focus between an application's
-- windows. When something did, the new tiled windows go up first and
-- then every visible floating window, new or not, so that a float that
-- was already there (a sticky one, say) is not buried by the tiles that
-- just arrived.
raiseOrder :: Ord a => S.Set a -> [a] -> [a] -> [a]
raiseOrder floats shown visible
    | null shown = []
    | otherwise  = filter (not . isFloat) shown ++ filter isFloat visible
  where isFloat = (`S.member` floats)

-- | The native floats that still are: those the window set floats, and
-- those a restore still holds to float again. A window leaves the rest by
-- any of several routes (sunk by a hotkey, destroyed, dropped by a hook),
-- and one left behind here is sent its old frame on top of the layout's
-- every time its workspace is shown.
stillNative :: Ord a => W.StackSet i l a sid sd -> M.Map a pending -> M.Map a r -> M.Map a r
stillNative ws pending = M.filterWithKey $ \w _ ->
    M.member w (W.floating ws) || M.member w pending

-- | Windows to park after a pass. Orphans (windows a layout left without a
-- rect) are always parked; the windows leaving the visible set only when
-- that set changed.
windowsToPark :: Bool -> [WindowRef] -> [WindowRef] -> [WindowRef]
windowsToPark visibleChanged leaving orphaned
    | visibleChanged = leaving ++ orphaned
    | otherwise = orphaned

-- | Manage a new window: run the manage hook, insert it into the current
-- workspace, and apply any hook-specified transformations (float, shift, etc.).
manage :: WindowInfo -> ManageHook -> M ()
manage wi hook = do
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    -- Don't manage if already managed
    ws <- gets windowset
    when (not (W.member wr ws)) $ do
        Endo transform <- userCodeDef (Endo id) (runManageHook hook wi)
        -- Destroy/recreate routing: if this pid's last window was
        -- destroyed recently ('unmanagedOrigin'), it is not a genuinely
        -- new window — it's a window mcmonad has already seen,
        -- continuing under a new identity (Gecko destroys and
        -- recreates the NSWindow across a native-fullscreen
        -- round-trip). Route it back to the
        -- workspace it already belonged to. The route runs *after*
        -- the manage hook's transform and wins when both apply, so a
        -- pinning rule like @doShift@ in the user's config only
        -- places a window the first time mcmonad sees it — it can't
        -- yank an already-known window back to a pinned workspace
        -- after the user has moved it elsewhere. 'route' is 'id' when
        -- there is no origin, so a genuinely new window is unaffected.
        now <- io getCurrentTime
        origins <- gets unmanagedOrigin
        let allTags = map W.tag (W.workspace (W.current ws)
                                 : map W.workspace (W.visible ws)
                                 ++ W.hidden ws)
            originTag = chooseOriginTag now allTags (wiPid wi) origins
            -- Computed here, not read back via 'gets windowset' after
            -- 'windows' below runs: 'windows' pushes the OverlaySnapshot
            -- as its very last step, so recording the ignore *after* it
            -- would miss that first push, and the window wouldn't reach
            -- the per-screen query until some unrelated later event pushed
            -- a fresh one.
            finalWs = placeManaged wr originTag transform ws
        modify $ \s -> s
            { windowMetadata  = M.insert wr (metadataFromInfo wi) (windowMetadata s)
            , unmanagedOrigin = M.delete (wiPid wi) (unmanagedOrigin s)
            }
        recordIfIgnored wr finalWs
        windows (const finalWs)
        -- A window routed to a hidden workspace never enters the
        -- visible set, so the 'windows' call above did not change it
        -- and issued no hides — the new window would sit on screen at
        -- whatever frame its app chose. Park it (and any other
        -- straggler) explicitly.
        whenJust originTag $ \_ -> reassertHiddenWindows

-- | If the manage hook (e.g. 'MCMonad.ManageHook.doIgnore') left this
-- window out of the given (post-hook) 'WindowSet', track it in
-- 'ignoredWindows' instead. mcmonad never positions or hides an ignored
-- window, so it has no workspace of its own — it's simply always
-- visible on whatever screen it physically sits on, under whatever
-- workspace that screen currently shows. 'MCMonad.IPC.QueryServer'
-- resolves that live, per query, from this identity-only record, so
-- there's nothing here to go stale across a workspace switch.
--
-- Takes the resulting 'WindowSet' explicitly rather than re-deriving it
-- via 'gets windowset', since at both call sites ('manage', before
-- 'windows' applies the hook's transform to the real state; and
-- 'manageSilent', right after its own direct 'modify') the authoritative
-- answer already exists locally — recomputing or re-reading it would
-- either run the hook's logic twice or, in 'manage', read stale state.
--
-- Logs each addition to 'ignoredWindows'.
recordIfIgnored :: WindowRef -> WindowSet -> M ()
recordIfIgnored wr finalWs =
    when (not (W.member wr finalWs)) $ do
        modify $ \s -> s { ignoredWindows = S.insert wr (ignoredWindows s) }
        io $ logTS $ "IGNORED: added " ++ show wr

-- | Insert a window into the StackSet without triggering layout.
-- Used during startup to batch-insert all existing windows.
manageSilent :: WindowInfo -> ManageHook -> M ()
manageSilent wi hook = do
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    ws <- gets windowset
    when (not (W.member wr ws)) $ do
        Endo transform <- userCodeDef (Endo id) (runManageHook hook wi)
        let finalWs = transform (W.insertUp wr ws)
        modify $ \s -> s
            { windowset = finalWs
            , windowMetadata = M.insert wr (metadataFromInfo wi) (windowMetadata s)
            }
        recordIfIgnored wr finalWs

-- | If this window's place is already known, put it back there — at its
-- position on its workspace, with its focus and floating state — and
-- report 'True'. 'False' means the caller should manage it as new.
--
-- Runs before the manage hook on every 'WindowCreated', for two kinds of
-- window:
--
-- * one a restore is still waiting for ('pendingRestore'). This is how a
--   window the daemon only enumerates late (an empty or partial startup
--   enumeration, an app slow to answer AX, a window the app hid and
--   re-showed) returns to its own workspace instead of landing on
--   whatever workspace happens to be current;
-- * one that left management moments ago under this very CGWindowID
--   ('reclaimOrigin'), so it never died. A window changing macOS Space
--   for native fullscreen can be reported destroyed and then found again
--   by mcmonad-core's reconcile sweep, going in and coming out.
restorePlacement :: WindowInfo -> M Bool
restorePlacement wi = do
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    now <- io getCurrentTime
    pend <- gets (M.lookup wr . pendingRestore)
    back <- gets (freshReclaim now wr . reclaimOrigin)
    let known = fmap (\pw -> (pw, Nothing, "enumerated late; restored")) pend
            <|> fmap (\d -> (dpPlace d, dpNative d, "was still there; returned")) back
    ws <- gets windowset
    modify $ \s -> s { pendingRestore = M.delete wr (pendingRestore s)
                     , reclaimOrigin = M.delete wr (reclaimOrigin s) }
    case known of
        Just (pw, native, what)
            | not (W.member wr ws)
            -- Not when its workspace no longer exists. Tags can't change
            -- at runtime, so this is defensive.
            , isJust (placePending wr pw ws) -> do
                modify $ \s -> s
                    { windowMetadata = M.insert wr (metadataFromInfo wi)
                                                   (windowMetadata s)
                    , nativeFloats = maybe id (M.insert wr) native (nativeFloats s)
                    -- If it was its process's last window, it is back and
                    -- there is no replacement to route.
                    , unmanagedOrigin = maybe id (const (M.delete (wiPid wi))) back (unmanagedOrigin s)
                    }
                io $ logTS $
                    "mcmonad: window " ++ show (wiWindowId wi)
                    ++ " (pid " ++ show (wiPid wi)
                    ++ ") " ++ what ++ " to workspace " ++ pwTag pw
                windows (\cur -> fromMaybe cur (placePending wr pw cur))
                -- Back on a hidden workspace, the visible set didn't
                -- change, so 'windows' issued no hides and the window
                -- sits wherever its app left it. Park it explicitly
                -- (same reasoning as the routed case in 'manage').
                ws' <- gets windowset
                unless (wr `elem` allVisibleWindows ws') reassertHiddenWindows
                return True
        _ -> return False

-- | The daemon reported this window id destroyed: stop waiting for it.
-- Persists when it changed anything — this mutation bypasses 'windows',
-- and the saved snapshot carries pending windows on their workspaces.
forgetPending :: Word32 -> M ()
forgetPending wid = do
    pend <- gets pendingRestore
    let pend' = M.filterWithKey (\w _ -> wrWindowId w /= wid) pend
    unless (M.size pend' == M.size pend) $ do
        modify $ \s -> s { pendingRestore = pend' }
        maybeSaveState

-- | Remove a window from management. Called when a window is destroyed.
unmanage :: WindowRef -> M ()
unmanage w = do
    ws <- gets windowset
    -- A window the manage hook ignored was never a 'windowset' member,
    -- so the block below (gated on membership) would otherwise never
    -- run for it — leaving both 'ignoredWindows' and 'windowMetadata'
    -- stale forever once it closes. Handled unconditionally, up front,
    -- since it's mutually exclusive with the membership case anyway.
    wasIgnored <- gets (S.member w . ignoredWindows)
    when wasIgnored $ do
        modify $ \s -> s
            { ignoredWindows = S.delete w (ignoredWindows s)
            , windowMetadata = M.delete w (windowMetadata s)
            }
        -- Logs each removal from 'ignoredWindows'.
        io $ logTS $ "IGNORED: removed " ++ show w ++ " (destroyed)"
    when (W.member w ws) $ do
        -- Remember where the pid's LAST window lived so 'manage' can
        -- route a destroy/recreate replacement (Gecko's fullscreen
        -- round-trip) back to it. Multi-window apps skip this: the
        -- surviving windows make "which workspace" ambiguous, and a
        -- genuinely new window of a running app belongs on the current
        -- workspace anyway.
        now <- io getCurrentTime
        when (W.peek ws == Just w) $
            modify $ \s -> s { suppressFrontAppUntil = Just (armKillChurnSuppression now) }
        let lastOfPid = not (any (\o -> o /= w && wrPid o == wrPid w)
                                 (W.allWindows ws))
        natives <- gets nativeFloats
        whenJust (placementOf w ws) $ \place -> do
            -- Exact-window origin, recorded unconditionally: if this
            -- window comes back under the same CGWindowID it never
            -- died, and it belongs exactly here.
            let !departed = Departed place (M.lookup w natives)
            modify $ \s -> s
                { reclaimOrigin =
                    M.insert w (departed, now) (pruneReclaims now (reclaimOrigin s))
                }
            when lastOfPid $ modify $ \s -> s
                { unmanagedOrigin =
                    M.insert (wrPid w) (pwTag place, now)
                             (pruneOrigins now (unmanagedOrigin s))
                }
        -- Clean from sticky, scratchpads and metadata before removing.
        -- (A native float leaves 'nativeFloats' when 'windows' sees that
        -- it no longer floats.)
        modify $ \s -> s
            { sticky           = S.delete w (sticky s)
            , scratchpads      = M.filter (/= w) (scratchpads s)
            , windowMetadata   = M.delete w (windowMetadata s)
            , parkRetries      = M.delete w (parkRetries s)
            }
        -- W.delete, not W.delete': delete' deliberately leaves the
        -- floating entry behind (xmonad keeps it for temporary
        -- removals), but a destroyed CGWindowID never comes back —
        -- the leaked entries accumulated in mcmonad.state by the
        -- hundreds before this used the full delete.
        windows (W.delete w)

-- | Replace every occurrence of one window with another across every
-- workspace, preserving exact stack position and floating geometry —
-- unlike removing and reinserting, which loses position. The two refs
-- are taken as a given correspondence; this does not look for or
-- validate one itself.
replaceWindowIdentity
    :: Ord a => a -> a
    -> W.StackSet String l a ScreenId ScreenDetail
    -> W.StackSet String l a ScreenId ScreenDetail
replaceWindowIdentity old new ws
    | old == new = ws
    | otherwise = (W.mapWorkspace replaceInWorkspace ws)
        { W.floating = case M.lookup old (W.floating ws) of
            Just rect -> M.insert new rect (M.delete old (W.floating ws))
            Nothing   -> W.floating ws
        }
  where
    replaceInWorkspace wsp = wsp { W.stack = fmap replaceInStack (W.stack wsp) }
    replaceInStack stk = stk
        { W.focus = sub (W.focus stk)
        , W.up    = map sub (W.up stk)
        , W.down  = map sub (W.down stk)
        }
    sub w = if w == old then new else w

-- | Collapse a destroy immediately followed by a create for the same
-- process into one state transition and one relayout, instead of the
-- destroy's removal and the create's insertion each pushing their own
-- layout pass — visible otherwise as the tiles briefly reflowing twice
-- in a row. Only called once the caller has already confirmed exactly
-- one destroy and one create for this pid arrived together; this does
-- not establish that correspondence itself, only acts on it.
--
-- Skips the manage hook: the window is inheriting the old window's
-- placement, which already went through the hook once. The old window is
-- not a native float; the caller sends those through the hook.
handleManagedReplacement :: WindowRef -> WindowInfo -> M ()
handleManagedReplacement old winfo = do
    ws <- gets windowset
    when (W.member old ws) $ do
        let new = WindowRef (wiWindowId winfo) (wiPid winfo)
        modify $ \s -> s
            { sticky = if S.member old (sticky s)
                           then S.insert new (S.delete old (sticky s))
                           else sticky s
            , scratchpads = M.map (\w -> if w == old then new else w) (scratchpads s)
            , windowMetadata = M.insert new (metadataFromInfo winfo)
                                   (M.delete old (windowMetadata s))
            }
        windows (replaceWindowIdentity old new)

-- ---------------------------------------------------------------------------
-- Layout messages

-- | Send a message to the layout on the current workspace. If the layout
-- handles it (returns a new layout), trigger a re-layout via 'windows'.
sendMessage :: Message a => a -> M ()
sendMessage m = do
    ws <- gets windowset
    let wsp = W.workspace (W.current ws)
        lay = W.layout wsp
    ml' <- userCodeDef Nothing $ handleMessage lay (someMessage m)
    whenJust ml' $ \l' -> do
        let wsp' = wsp { W.layout = l' }
            cur' = (W.current ws) { W.workspace = wsp' }
        modify $ \s -> s { windowset = (windowset s) { W.current = cur' } }
        windows id  -- trigger relayout

-- | Send a message to the current layout without refreshing the screen.
-- Useful for batching multiple messages before a single refresh.
sendMessageWithNoRefresh :: Message a => a -> M ()
sendMessageWithNoRefresh m = do
    ws <- gets windowset
    let wsp = W.workspace (W.current ws)
        lay = W.layout wsp
    ml' <- userCodeDef Nothing $ handleMessage lay (someMessage m)
    whenJust ml' $ \l' -> do
        let wsp' = wsp { W.layout = l' }
            cur' = (W.current ws) { W.workspace = wsp' }
        modify $ \s -> s { windowset = (windowset s) { W.current = cur' } }

-- ---------------------------------------------------------------------------
-- Window actions

-- | Close whatever window macOS currently has focused, not just a
-- 'windowset' member: a 'MCMonad.ManageHook.doIgnore'd window (e.g.
-- System Settings) is never in 'windowset', so 'withFocused' would
-- silently do nothing while one is focused. Asynchronous, same as
-- 'jumpToActiveWindow' — the close happens when
-- 'MCMonad.IPC.FocusedWindowQueryResponse' arrives.
--
-- If another window remains on the current workspace, explicitly focus
-- it right away rather than letting macOS decide: closing the last
-- *visible* window of its app normally hands focus to whatever app was
-- active before, which can be on a different workspace entirely, and
-- 'MCMonad.Main' would otherwise read that as a deliberate switch and
-- follow it there. Asserting our own choice first pre-empts that. If no
-- window remains (the workspace becomes empty), there is nothing to
-- assert — arm 'suppressFrontAppUntil' instead, so that same reflex is
-- read as noise from this close rather than real intent.
kill :: M ()
kill = queryFocusedWindow $ \w -> do
    conn <- asks connection
    ws <- gets windowset
    when (W.member w ws) $ do
        when (W.peek ws == Just w) $ do
            now <- io getCurrentTime
            modify $ \s -> s { suppressFrontAppUntil = Just (armKillChurnSuppression now) }
        whenJust (W.peek (W.delete w ws)) $ \nw ->
            io $ sendCommand conn (FocusWindow (wrWindowId nw) (wrPid nw))
    io $ sendCommand conn (CloseWindow (wrWindowId w) (wrPid w))

-- | Fetch the window macOS currently has focused and run an action on it,
-- bypassing 'windowset' (see 'kill'). Asynchronous: only sends the query
-- here, @f@ runs later when 'MCMonad.IPC.FocusedWindowQueryResponse'
-- arrives — see the handler in "MCMonad.Main". When macOS has no focused
-- window the daemon says so and @f@ is dropped without running.
queryFocusedWindow :: (WindowRef -> M ()) -> M ()
queryFocusedWindow f = do
    modify $ \s -> s { pendingFocusQueries = pendingFocusQueries s ++ [f] }
    conn <- asks connection
    io $ sendCommand conn QueryFocusedWindow

-- | Perform an action on the focused window, if there is one.
withFocused :: (WindowRef -> M ()) -> M ()
withFocused f = do
    ws <- gets windowset
    whenJust (W.peek ws) f

-- | Make a window visible by sending a ShowWindows command.
reveal :: WindowRef -> M ()
reveal w = do
    conn <- asks connection
    io $ sendCommand conn (ShowWindows [wrWindowId w])

-- | Set focus to a specific window.
setFocus :: WindowRef -> M ()
setFocus w = do
    conn <- asks connection
    io $ sendCommand conn (FocusWindow (wrWindowId w) (wrPid w))

-- | Jump to the workspace holding the window macOS currently considers
-- focused, and focus it. Useful after clicking a Dock icon for an app
-- whose window sits on an off-screen workspace: mcmonad's StackSet focus
-- does not follow such activations (the AX\/NSWorkspace resolve helpers
-- only act on the current workspace), so we ask the daemon where focus
-- actually landed and follow it. See 'queryFocusedWindow' for the
-- asynchronous mechanics.
jumpToActiveWindow :: M ()
jumpToActiveWindow = queryFocusedWindow $ \wr -> do
    ws <- gets windowset
    when (W.member wr ws) $ focusWindowAnywhere wr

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

-- ---------------------------------------------------------------------------
-- Launching programs

-- | Spawn an external process. The process is fully detached from the
-- window manager.
spawn :: String -> M ()
spawn cmd = io $ void $ forkIO $ void $
    createProcess (shell cmd)
        { close_fds = True
        , create_group = True
        }

-- ---------------------------------------------------------------------------
-- Timers
--
-- Timers are owned by the brain (state of record) but rendered + clocked
-- by mcmonad-core. The brain holds the canonical list in 'MState.timers';
-- whenever it changes, 'pushTimers' ships the full list to the daemon (which
-- redraws the menubar countdown and re-arms its 1-second fire tick) and
-- 'syncTimers' additionally persists it so the timers survive a Mod-q /
-- launchd restart. The daemon detects fire from its own wall clock and
-- reports it back as a 'MCMonad.IPC.TimerFired' event; the handler in
-- "MCMonad.Main" then drops the timer and re-syncs.

-- | Current wall-clock time as POSIX epoch seconds (UTC). Matches the
-- daemon's @Date().timeIntervalSince1970@ exactly, so a 'Timer.tmFireAt'
-- computed here lines up with mcmonad-core's countdown.
nowEpoch :: IO Double
nowEpoch = realToFrac <$> getPOSIXTime

-- | Ship the current timer list to mcmonad-core for rendering and firing.
-- Called on startup (to resume restored timers) and after every timer
-- mutation. Sends the full list — the daemon treats it as authoritative.
pushTimers :: M ()
pushTimers = do
    conn <- asks connection
    ts   <- gets timers
    io $ sendCommand conn (SetTimers ts)

-- | Persist the timer list right now, alongside window state. Unthrottled
-- (unlike the 'windows' save path): timer edits are infrequent and must
-- survive an immediate crash or restart.
saveTimersIO :: M ()
saveTimersIO = do
    snap <- currentSnapshot
    -- Through the mirror, like every other save: the exit path and the
    -- deferred flush write whatever the mirror holds, and a mirror that
    -- missed this snapshot would put the previous timer list back.
    ref <- asks latestSnapshot
    io $ writeIORef ref (Just snap) >> saveStateIO snap

-- | Resync after a timer mutation: push the new list to the daemon and
-- persist it. The single funnel every timer event handler calls.
syncTimers :: M ()
syncTimers = pushTimers >> saveTimersIO

-- ---------------------------------------------------------------------------
-- Timer activity journal
--
-- An append-only JSONL log of every timer lifecycle event, written to
-- @~/.local/state/mcmonad/timers.jsonl@. Unlike the state file (a snapshot,
-- overwritten on each save) this is a permanent history, so the user can
-- reconstruct what they were doing at the computer after the fact. One
-- self-contained JSON object per line: a UTC @ts@, the @event@ name, and
-- the event-specific fields (label, workspace, durations). Best-effort —
-- a write failure is logged but never raised, so journalling can't take
-- down the WM (same discipline as 'saveStateIO').

-- | Path to the timer activity journal (XDG state dir).
getTimerJournalFile :: IO FilePath
getTimerJournalFile = do
    home <- getHomeDirectory
    return (home </> ".local" </> "state" </> "mcmonad" </> "timers.jsonl")

-- | Format an absolute POSIX-epoch-seconds timestamp (as carried by
-- 'MCMonad.Core.Timer.tmFireAt') as an ISO-8601 UTC string.
isoFromEpoch :: Double -> String
isoFromEpoch = iso8601Show . posixSecondsToUTCTime . realToFrac

-- | Append one timer event to the journal: a UTC @ts@, the @event@ name,
-- then the supplied fields. The single low-level writer the typed
-- @journal*@ helpers funnel through.
journalTimer :: String -> [Pair] -> M ()
journalTimer event extra = io $ do
    now <- getCurrentTime
    let obj  = Aeson.object (("ts" .= iso8601Show now) : ("event" .= event) : extra)
        line = Aeson.encode obj <> LBS.singleton 0x0A  -- one object per line
    (do f <- getTimerJournalFile
        createDirectoryIfMissing True (takeDirectory f)
        LBS.appendFile f line)
        `catch` \e ->
            logTS $ "mcmonad: timer journal write failed: "
                ++ show (e :: IOException)

-- | Common identity fields shared by most journal events.
timerIdentity :: Timer -> [Pair]
timerIdentity t =
    [ "id" .= tmId t, "label" .= tmLabel t, "workspace" .= tmWorkspace t ]

-- | A fresh countdown was set from Spotlight. Carries the requested
-- duration and the absolute fire time.
journalStarted :: Double -> Timer -> M ()
journalStarted secs t = journalTimer "started" $
    timerIdentity t ++
    [ "durationSec" .= (round secs :: Int), "fireAt" .= isoFromEpoch (tmFireAt t) ]

-- | A fired timer was re-armed from its reminder card.
journalSnoozed :: Double -> Timer -> M ()
journalSnoozed secs t = journalTimer "snoozed" $
    timerIdentity t ++
    [ "durationSec" .= (round secs :: Int), "fireAt" .= isoFromEpoch (tmFireAt t) ]

-- | A timer reached its deadline.
journalFired :: Timer -> M ()
journalFired t = journalTimer "fired" (timerIdentity t)

-- | A still-running timer was cancelled; records how much time was left.
journalCancelled :: Timer -> M ()
journalCancelled t = do
    now <- io nowEpoch
    journalTimer "cancelled" $
        timerIdentity t ++ [ "remainingSec" .= (round (max 0 (tmFireAt t - now)) :: Int) ]

-- | A reminder card was dismissed (the timer had already fired).
journalDismissed :: String -> String -> M ()
journalDismissed lbl ws =
    journalTimer "dismissed" [ "label" .= lbl, "workspace" .= ws ]

-- | The user jumped to a timer's origin workspace from its reminder card.
journalJumped :: String -> String -> M ()
journalJumped lbl ws =
    journalTimer "jumped" [ "label" .= lbl, "workspace" .= ws ]

-- ---------------------------------------------------------------------------
-- State persistence

-- | Gather everything the state file records from 'MState'. The single
-- source for every save site, so they can never disagree about what
-- gets written.
currentSnapshot :: M StateSnapshot
currentSnapshot = do
    ws   <- gets windowset
    def  <- asks layoutDefault
    ts   <- gets timers
    nid  <- gets nextTimerId
    pend <- gets pendingRestore
    learned <- gets learnedAffinity
    natives <- gets nativeFloats
    return StateSnapshot
        { snWindowSet   = ws
        , snLayoutDefault = def
        , snAffinity    = visibleAffinities ws
        , snLearned     = learned
        , snNativeFloats = natives
        , snTimers      = ts
        , snNextTimerId = nid
        , snPending     = pend
        }

-- | Atomically write a 'StateSnapshot' to
-- @~\/.config\/mcmonad\/mcmonad.state@.
--
-- Called automatically by 'windows' (throttled — see
-- 'saveThrottleSeconds'), explicitly by 'restart' before @exec@, and
-- by the exit path in "MCMonad.Main". Pending windows are written on
-- their workspaces ('mergePending'), so the file records where every
-- window belongs whether or not the daemon has confirmed it yet, and
-- a restart in the middle of a restore re-derives the same pending
-- set. Write is atomic via tempfile + rename. File mode is 0600.
-- Errors are logged but never raised; a transient disk hiccup must
-- not crash the WM.
saveStateIO :: StateSnapshot -> IO ()
saveStateIO snap = do
    let ws = mergePending (snPending snap) (snWindowSet snap)
        snapshot = windowSetToSerial ws (snAffinity snap)
                                     (snTimers snap) (snNextTimerId snap)
        extras = pruneExtras
            (S.fromList (map W.tag (W.workspaces ws)))
            (S.fromList (W.allWindows ws))
            (StateExtras (snLearned snap) (snNativeFloats snap)
                         (Just (snapshotLayouts (snLayoutDefault snap) ws)))
    sf <- getStateFile
    -- One writer at a time. The event loop, the deferred flush thread and
    -- the exit path all save, and they share the temporary files.
    withMVar stateWriteLock $ \() ->
        (do writeFileAtomic (extrasFileFor sf) (LBS.writeFile `flip` encodeExtras extras)
            writeFileAtomic sf (`writeFile` show snapshot))
            `catch` \e ->
                logTS $ "mcmonad: state save failed: " ++ show (e :: IOException)

-- | Serialises writes of the state files within this process. The brain is
-- their only writer, but it writes from more than one thread.
stateWriteLock :: MVar ()
stateWriteLock = unsafePerformIO (newMVar ())
{-# NOINLINE stateWriteLock #-}

-- | Write a file so that a reader sees either the old contents or the new,
-- never a partial write: fill a temporary file beside it, make it private,
-- and rename it into place.
writeFileAtomic :: FilePath -> (FilePath -> IO ()) -> IO ()
writeFileAtomic path fill = do
    let tmp = path ++ ".tmp"
    fill tmp
    Posix.setFileMode tmp 0o600
    Posix.rename tmp path

-- | Keep a copy of the state file as it is on disk now, under
-- @mcmonad.state@ plus the given suffix. For the moments when this start
-- is about to save something that holds less than the file does.
keepStateCopy :: String -> IO ()
keepStateCopy suffix = do
    sf <- getStateFile
    (do copyFile sf (sf ++ suffix)
        Posix.setFileMode (sf ++ suffix) 0o600
        logTS $ "mcmonad: kept a copy of the saved state at " ++ sf ++ suffix)
        `catch` \e ->
            logTS $ "mcmonad: could not keep " ++ sf ++ suffix ++ ": " ++ show (e :: IOException)

-- | The file beside the state file that holds 'StateExtras'.
extrasFileFor :: FilePath -> FilePath
extrasFileFor = (++ ".extras")

-- | Read the state saved beside the main file. A missing file is the
-- ordinary first start after an upgrade from a brain that never wrote one,
-- and yields 'noExtras'. A file that cannot be read or understood is moved
-- aside to @.extras.bak@ and reported; what it held (which screen hidden
-- workspaces prefer, which windows are native floats) is then unknown, and
-- 'noExtras' says so.
loadExtrasIO :: IO StateExtras
loadExtrasIO = do
    ef <- extrasFileFor <$> getStateFile
    exists <- doesFileExist ef
    if not exists then return noExtras else
        (do bytes <- LBS.readFile ef
            case decodeExtras bytes of
                Right extras -> return extras
                Left err -> do
                    logTS $ "mcmonad: " ++ ef ++ " not understood (" ++ err ++ "); moving to .bak"
                    Posix.rename ef (ef ++ ".bak")
                    return noExtras)
            `catch` \e -> do
                logTS $ "mcmonad: could not read " ++ ef ++ ": " ++ show (e :: IOException)
                return noExtras

-- | Read the saved state from disk, if any. Returns 'Nothing' when:
--
--   * the file doesn't exist (first-ever run on this user);
--   * the file fails to parse (older format, hand-edited, corrupt);
--   * the @ssVersion@ field is unsupported (version 3 is migrated on save).
--
-- In the failure cases, the stale file is moved aside to
-- @mcmonad.state.bak@ so the next 'saveStateIO' doesn't overwrite
-- what might be the only copy the user has — they can recover it
-- manually if they want.
--
-- On success the snapshot just loaded is also copied to
-- @mcmonad.state.prev@. The first save of the new session overwrites
-- @mcmonad.state@ with whatever the restore produced; if that ever
-- turns out to be wrong, the previous session's last snapshot is
-- still on disk to recover from by hand.
loadStateIO :: IO (Maybe (SerialState WindowRef))
loadStateIO = do
    sf <- getStateFile
    exists <- doesFileExist sf
    if not exists
        then return Nothing
        else (do
            contents <- readFile' sf
            case reads contents of
                [(saved, _)]
                    | ssVersion saved `elem` [3, persistenceVersion] -> do
                        logTS $
                            "mcmonad: loaded saved state from " ++ sf
                        keepPrevious sf contents
                        return (Just saved)
                _ -> do
                    logTS $
                        "mcmonad: saved state at " ++ sf
                        ++ " is unreadable or has wrong version; moving to .bak"
                    Posix.rename sf (sf ++ ".bak")
                    return Nothing)
            `catch` \e -> do
                -- Could not even read it. The next save would replace it,
                -- so move it aside first; a rename needs no read access.
                logTS $
                    "mcmonad: state load failed: " ++ show (e :: IOException)
                    ++ "; moving the file to .bak"
                Posix.rename sf (sf ++ ".bak") `catch` \e' ->
                    logTS $ "mcmonad: could not move it aside: " ++ show (e' :: IOException)
                return Nothing
  where
    keepPrevious sf contents = do
        let prev = sf ++ ".prev"
            tmp  = prev ++ ".tmp"
        (do writeFile tmp contents
            Posix.setFileMode tmp 0o600
            Posix.rename tmp prev)
            `catch` \e ->
                logTS $ "mcmonad: could not keep " ++ prev
                    ++ ": " ++ show (e :: IOException)

-- | Is a process with this pid still running?
--
-- The one piece of positive evidence the restore can get about a
-- saved window the daemon did not enumerate: a window cannot outlive
-- its process, so a dead pid means a dead window, while a live pid
-- means nothing either way and the window stays pending. POSIX
-- @kill(2)@ with the null signal — the same portable process-table
-- access 'spawn' and 'restart' already rely on, not a macOS API.
-- @EPERM@ is "exists, not ours": alive.
pidAlive :: Int32 -> IO Bool
pidAlive pid =
    (signalProcess nullSignal (fromIntegral pid) >> return True)
        `catch` \e -> return (isPermissionError (e :: IOException))

-- | The mcmonad config directory: @~\/.config\/mcmonad@.
getConfigDir :: IO FilePath
getConfigDir = do
    home <- getHomeDirectory
    return (home </> ".config" </> "mcmonad")

-- | Path to the user's custom config source.
getConfigSource :: IO FilePath
getConfigSource = (</> "mcmonad.hs") <$> getConfigDir

-- | Path to the compiled custom binary.
getCustomBinary :: IO FilePath
getCustomBinary = (</> ("mcmonad-" ++ arch ++ "-" ++ os)) <$> getConfigDir

-- | Path to the serialised state file for transparent restart.
getStateFile :: IO FilePath
getStateFile = (</> "mcmonad.state") <$> getConfigDir

-- | Recompile the user's @mcmonad.hs@.  Returns 'True' on success (or if
-- no custom config exists).
--
-- Requires @$MCMONAD_GHC@ to point to a GHC that has the mcmonad library
-- in its package database.  The home-manager module and app bundle both
-- set this automatically.
recompile :: IO Bool
recompile = do
    src <- getConfigSource
    exists <- doesFileExist src
    if not exists
        then return True
        else do
            mGhc <- lookupEnv "MCMONAD_GHC"
            case mGhc of
                Nothing -> do
                    logTS $ unlines
                        [ "mcmonad: MCMONAD_GHC is not set."
                        , "  Set MCMONAD_GHC to a ghc that has the mcmonad library"
                        , "  in its package database. The home-manager module and"
                        , "  .app bundle set this automatically."
                        ]
                    return False
                Just ghc -> do
                    bin <- getCustomBinary
                    logTS $ "mcmonad: recompiling " ++ src ++ " with " ++ ghc
                    -- A config directory may carry extra modules under
                    -- modules/. The bare -i clears GHC's implicit "." so
                    -- that, on a case-insensitive filesystem, mcmonad.hs
                    -- is not taken for the MCMonad library module. Same
                    -- flags as the home-manager activation step.
                    let modulesDir = takeDirectory src </> "modules"
                    hasModules <- doesDirectoryExist modulesDir
                    let searchPath = if hasModules then ["-i", "-i" ++ modulesDir] else []
                    (exit, _, err) <- readProcessWithExitCode ghc
                        (["--make", src] ++ searchPath ++ ["-o", bin, "-v0"]) ""
                    case exit of
                        ExitSuccess -> do
                            -- Stamp the binary with the protocol version it
                            -- reports itself. The launcher reads this
                            -- sidecar and refuses a custom binary whose
                            -- stamp differs from the bundle's — that
                            -- prevents the crash-loop when the IPC has moved
                            -- on but the user's Mod-q-compiled binary
                            -- hasn't. It has to be the new binary's answer:
                            -- the library on disk can be newer than this
                            -- running process, and this process's own
                            -- version would then vouch for a binary that
                            -- speaks a different protocol.
                            (stampExit, stamp, _) <-
                                readProcessWithExitCode bin ["--protocol-version"] ""
                            case stampExit of
                                ExitSuccess -> do
                                    writeFile (bin ++ ".proto") stamp
                                    logTS "mcmonad: recompile succeeded"
                                    return True
                                _ -> do
                                    logTS "mcmonad: recompiled binary did not report a protocol version; not using it"
                                    removeFile (bin ++ ".proto") `catch` \e ->
                                        unless (isDoesNotExistError e) $
                                            logTS ("mcmonad: could not remove the old stamp: " ++ show e)
                                    return False
                        _ -> do
                            logTS $ "mcmonad: recompile FAILED:\n" ++ err
                            return False

-- | Recompile and restart the Haskell process.  The Swift daemon stays
-- running and the new process reconnects.
--
-- 1. Serialise 'WindowSet' + 'StableWindowId' state to disk
-- 2. Recompile @~\/.config\/mcmonad\/mcmonad.hs@ (if it exists)
-- 3. @exec@ the new binary (or self) with @--resume@
--
-- The @--resume@ flag is kept for backwards compatibility but is now
-- vestigial: every mcmonad startup checks for the saved state file and
-- restores from it when present, regardless of how it was launched.
restart :: M ()
restart = do
    -- 1. Serialise state
    snap <- currentSnapshot
    io $ do
        sf <- getStateFile
        saveStateIO snap
        logTS $ "mcmonad: state written to " ++ sf

    -- 2. Recompile
    ok <- io recompile
    unless ok $ io $ logTS "mcmonad: recompile failed, restarting with old binary"

    -- 3. Determine which binary to exec.
    --    Use the custom binary only when its protocol-version stamp
    --    matches ours; otherwise fall back to self (the bundled
    --    binary). Without this check, a failed Mod-q recompile (or a
    --    stale binary left over from an mcmonad upgrade) would exec a
    --    binary that speaks the wrong IPC and crash-loop.
    io $ do
        customBin <- getCustomBinary
        hasCustom <- doesFileExist customBin
        customStampOk <- if hasCustom then checkProtoStamp customBin else return False
        self <- getExecutablePath
        let bin = if hasCustom && customStampOk then customBin else self
        when (hasCustom && not customStampOk) $
            logTS $
                "mcmonad: custom binary " ++ customBin
                ++ " has missing/mismatched protocol stamp; using bundled"
        logTS $ "mcmonad: exec " ++ bin ++ " --resume"
        executeFile bin False ["--resume"] Nothing
  where
    checkProtoStamp customBin = do
        let stamp = customBin ++ ".proto"
        exists <- doesFileExist stamp
        if not exists
            then return False
            else do
                contents <- readFile stamp
                case reads contents :: [(Int, String)] of
                    [(n, _)] -> return (n == protocolVersion)
                    _        -> return False

-- ---------------------------------------------------------------------------
-- Screens

-- | Get the workspace tag visible on a given screen.
screenWorkspace :: ScreenId -> M (Maybe String)
screenWorkspace sc = do
    ws <- gets windowset
    return $ W.lookupWorkspace sc ws

-- | Handle a change in screen configuration. Redistributes workspaces
-- across the new set of screens, preserving as much state as possible.
--
-- Screen *identity* is what gets preserved, not list position. An
-- earlier version rebuilt the assignment from
-- @current : visible ++ hidden@ and handed the head to @S 0@, which
-- meant that whenever the focused screen was not @S 0@, every
-- @didChangeScreenParameters@ notification swapped the monitors'
-- workspaces — and that notification fires for far more than
-- plug/unplug (resolution changes, display sleep, menu-bar geometry).
-- The visible symptom was windows ping-ponging between displays.
--
-- The rule now: a screen id that still exists keeps whatever workspace
-- it was showing, and the focused screen stays focused if it survived.
-- Only genuinely orphaned workspaces (their monitor went away) get
-- redistributed, and they fill vacancies before the hidden pool does,
-- so unplugging a display doesn't strand its workspace.
rescreen :: [ScreenInfo] -> M ()
rescreen newScreens = do
    ws <- gets windowset
    let newDetails = zipWith (\i si -> (S i, SD (siFrame si)))
                             [0 :: Int ..] newScreens
        roles'     = M.fromList (zipWith (\i si -> (S i, siRole si))
                                         [0 :: Int ..] newScreens)
        liveSids   = S.fromList (map fst newDetails)
    io $ logTS $ "mcmonad: screens "
        ++ unwords [ show i ++ "=" ++ roleName (siRole si)
                   | (i, si) <- zip [0 :: Int ..] newScreens ]
    case reassignScreens newDetails ws of
        Nothing  -> return ()   -- no screens at all: nothing sensible to do
        Just ws' -> do
            -- Then give each role's screen the workspace that belongs to
            -- it: the one it showed last, or the first the rules send
            -- there. A screen that went away takes its workspace with it
            -- (hidden, resolving to Primary until the screen is back).
            mode   <- gets workspaceViewMode
            rules  <- gets affinityRules
            lastOn <- gets lastOnRole
            order  <- gets workspaceOrder
            let placed = case mode of
                    Affine  -> placeForRoles rules roles' lastOn order ws'
                    Classic -> ws'
            modify $ \s -> s
                { windowset   = placed
                , screenRoles = roles'
                -- Drop affinities pointing at screens that no longer exist.
                , learnedAffinity    = M.filter (`S.member` liveSids) (learnedAffinity s)
                }
            windows id  -- trigger relayout
            -- The visible set has usually not changed, so that parked
            -- nothing, and the screens are also reported when the active
            -- macOS Space changes, which un-parks windows silently.
            reassertHiddenWindows

-- | The pure half of 'rescreen': map the new @(ScreenId, ScreenDetail)@
-- list onto the existing workspaces. 'Nothing' when there are no
-- screens to assign to.
--
-- Generic over the workspace/window types so the properties can drive
-- it directly.
reassignScreens
    :: (Eq i, Eq sid, Ord sid)
    => [(sid, sd)]
    -> W.StackSet i l a sid sd
    -> Maybe (W.StackSet i l a sid sd)
reassignScreens newDetails ws = case assigned of
    []           -> Nothing
    (firstScr:_) ->
        let newCurrent = case find ((== oldCurrentSid) . W.screen) assigned of
                Just scr -> scr
                Nothing  -> firstScr   -- focused monitor was unplugged
        in Just ws { W.current = newCurrent
                   , W.visible = filter ((/= W.screen newCurrent) . W.screen)
                                        assigned
                   , W.hidden  = newHidden
                   }
  where
    liveSids      = S.fromList (map fst newDetails)
    oldScreens    = screensOf ws
    oldCurrentSid = W.screen (W.current ws)
    heldBySid     = M.fromList [ (W.screen s, W.workspace s) | s <- oldScreens ]

    -- Workspaces whose monitor disappeared, then the hidden pool.
    -- Orphans first: they were on a screen a moment ago, so they are the
    -- better candidates for a newly-appeared one.
    orphans = [ W.workspace s | s <- oldScreens
              , not (W.screen s `S.member` liveSids) ]
    pool    = orphans ++ W.hidden ws

    -- Walk the new screen list, giving each id back its own workspace
    -- where possible and drawing from the pool otherwise.
    (assigned, newHidden) = assign newDetails pool
    assign []               leftover = ([], leftover)
    assign ((sid, sd):rest) leftover =
        case M.lookup sid heldBySid of
            Just wsp ->
                let (done, rest') = assign rest leftover
                in (W.Screen wsp sid sd : done, rest')
            Nothing -> case leftover of
                (wsp:leftover') ->
                    let (done, rest') = assign rest leftover'
                    in (W.Screen wsp sid sd : done, rest')
                [] -> assign rest []   -- no workspace to spare

-- ---------------------------------------------------------------------------
-- Viewing workspaces by learnedAffinity

-- | View a workspace the configured way. 'Affine': it appears on its
-- role's screen — 'Primary' while that screen is away — and focus follows
-- it; when focus crosses screens the pointer follows too if the config
-- warps on switch or focus follows the mouse (otherwise the next mouse
-- move would hand focus straight back). 'Classic': xmonad's greedy view.
viewWorkspace :: String -> M ()
viewWorkspace tag = do
    mode <- gets workspaceViewMode
    case mode of
        Classic -> windows (W.greedyView tag)
        Affine  -> do
            cur <- gets (W.screen . W.current . windowset)
            view <- affineView
            windows (view tag)
            now <- gets (W.screen . W.current . windowset)
            when (now /= cur) warpIfConfigured

-- | 'MCMonad.Affinity.viewByRole' with the brain's current rules, roles,
-- per-role history and workspace order filled in.
affineView :: M (String -> WindowSet -> WindowSet)
affineView = do
    roles  <- gets screenRoles
    rules  <- gets affinityRules
    lastOn <- gets lastOnRole
    order  <- gets workspaceOrder
    return (viewByRole rules roles lastOn order)

-- | Warp the pointer after focus moved to another screen, when the config
-- asks for it (pointer warping, or focus-follows-mouse, which would
-- otherwise hand focus straight back).
warpIfConfigured :: M ()
warpIfConfigured = do
    warp <- gets warpOnSwitch
    ffm  <- gets focusFollows
    when (warp || ffm) warpToFocus

-- | Focus a managed window on any workspace, shown or hidden. Every focus
-- change that can bring a hidden workspace on screen goes through here
-- (launcher and menu picks, the jump hotkey, following an app switch), so
-- in 'Affine' mode the workspace always lands on its role's screen.
-- 'Classic' keeps xmonad's behaviour: the workspace comes to the current
-- screen.
focusWindowAnywhere :: WindowRef -> M ()
focusWindowAnywhere w = do
    mode <- gets workspaceViewMode
    case mode of
        Classic -> windows (W.focusWindow w)
        Affine  -> do
            roles  <- gets screenRoles
            rules  <- gets affinityRules
            lastOn <- gets lastOnRole
            order  <- gets workspaceOrder
            cur <- gets (W.screen . W.current . windowset)
            hidden <- gets (\s -> maybe False (`elem` map W.tag (W.hidden (windowset s)))
                                         (W.findTag w (windowset s)))
            windows (focusByRole rules roles lastOn order w)
            now <- gets (W.screen . W.current . windowset)
            when (hidden && now /= cur) warpIfConfigured

-- | Put the pointer on the focused window, or in the middle of the
-- current screen when its workspace is empty.
warpToFocus :: M ()
warpToFocus = do
    ws    <- gets windowset
    rects <- gets windowRects
    let scr = W.current ws
        Rectangle sx sy sw sh = screenRect (W.screenDetail scr)
        (x, y) = case W.peek ws >>= (`M.lookup` rects) of
            Just (Rectangle rx ry rw rh) -> (rx + rw / 2, ry + rh / 2)
            Nothing                      -> (sx + sw / 2, sy + sh / 2)
    withConnection $ \conn -> io $ sendCommand conn (WarpMouse x y)

-- ---------------------------------------------------------------------------
-- Utilities

-- | Perform an action if the value is 'Just'.
whenJust :: Monad m => Maybe a -> (a -> m ()) -> m ()
whenJust Nothing  _ = return ()
whenJust (Just a) f = f a
