module MCMonad.Runtime.Operations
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
    , parkRetry
    , maxParkRetries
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
    , revealing
    , saveNow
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
import Control.Exception (Exception(..), IOException, catch, evaluate, throwIO)
import Control.Monad (forM_, guard, void, unless, when)
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (atomicModifyIORef', readIORef, writeIORef)
import Data.Int (Int32)
import Data.List (sortBy)
import Data.Word (Word32)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Monoid (Endo(..))
import Data.Ord (Down(..), comparing)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import System.Directory (copyFile, doesFileExist, getHomeDirectory)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO (readFile')
import System.IO.Unsafe (unsafePerformIO)
import System.IO.Error (isPermissionError)
import qualified System.Posix.Files as Posix
import System.Posix.Signals (nullSignal, signalProcess)

import MCMonad.Affinity (focusByRole, placeForRoles, viewByRole)
import qualified XMonad.StackSet as W

import MCMonad.Core
import qualified MCMonad.Kernel as K
import MCMonad.Kernel
    ( placeManaged, raiseOrder, replaceWindowIdentity, stillNative, windowsToPark )
import MCMonad.Kernel.Affinity (reassignScreens, visibleRoles)
import MCMonad.Kernel.Geometry
    ( RepairStep(..), repairStep, maxRepairAttempts, retainRepairs, parkRetry, maxParkRetries
    , frameIsParked, findScreenForWindow, rectOverlapArea, screenAt, crossedScreenTag )
import MCMonad.IPC
import MCMonad.ManageHook (ManageHook, runManageHook)
import MCMonad.Persistence
    ( SerialState(..), persistenceVersion, windowSetToSerial
    , mergePending, placementOf, placePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras, snapshotLayouts
    )

-- | Apply one edit, then interpret a complete display plan. The user's
-- layout sees the new workspace and any sticky moves before it runs.
windows :: (WindowSet -> WindowSet) -> M ()
windows edit = do
    before <- gets $ \s -> K.Snapshot
        { K.desktop = windowset s
        , K.mapped = mapped s
        , K.sticky = sticky s
        , K.native = nativeFloats s
        , K.pending = M.keysSet (pendingRestore s)
        }
    change <- case K.transition edit before of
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
    plan <- K.project tryLayout change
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
applyPlan plan = withConnection $ \conn -> do
    let send = io . sendCommand conn
        frames = K.assignments (K.frames plan)
        ws = K.result plan
        target = W.peek ws
    debug <- io (isJust <$> lookupEnv "MCMONAD_DEBUG")
    when debug $ io $ do
        logTS $ "WINDOWS: visible=" ++ show (S.size (K.visible plan))
            ++ " raise=" ++ show (map wrWindowId (K.raise plan))
            ++ " park=" ++ show (map wrWindowId (K.park plan))
        logTS $ "FRAMES: " ++ show [(wrWindowId w, r) | (w,r) <- frames]
    unless (null frames) $
        send (SetFrames (map toFrameAssignment frames))
    unless (null (K.raise plan)) $
        send (ShowWindows (map wrWindowId (K.raise plan)))
    unless (null (K.park plan)) $
        send (HideWindows (map wrWindowId (K.park plan)))
    forM_ (K.focus plan) $ \w -> send (FocusWindow (wrWindowId w) (wrPid w))

    now <- io getCurrentTime
    when (K.movedFocus plan) $
        modify $ \s -> s { pendingWorkspaceFocus = Nothing, emptyWorkspaceGuardUntil = Nothing }
    when (isNothing target) $
        modify $ \s -> s { emptyWorkspaceGuardUntil = Just (armEmptyWorkspaceGuard now) }
    modify $ \s -> s
        { windowRects = K.positions plan
        , frameRepairs = retainRepairs (K.positions plan) (frameRepairs s)
        , mapped = K.visible plan
        , focusIntent = armingIntent now (K.settling plan) target
        }

    notifySnapshot Indicator
    warp <- gets warpOnSwitch
    when warp $ forM_ (K.warp plan) (send . uncurry WarpMouse)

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
    let toHide = K.hiddenWindows stickySet ws
    unless (null toHide) $ do
        conn <- asks connection
        io $ sendCommand conn (HideWindows (map wrWindowId toHide))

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
    -- Swift rereads a defied frame after a grace period. A newer plan can
    -- have parked the window, reused its id or replaced the target by then.
    current <- gets (M.lookup (WindowRef wid pid) . windowRects)
    when (current == Just want) $ do
        attempts <- gets (maybe 0 frAttempts . M.lookup wid . frameRepairs)
        case repairStep want actual attempts of
            RepairForget -> do
                modify $ \s -> s { frameRepairs = M.delete wid (frameRepairs s) }
                when (attempts > 0) $ io $ logTS $
                    "REPAIR: " ++ show wid ++ " settled after " ++ show attempts ++ " attempt(s)"
            RepairDone ->
                io $ logTS $ "REPAIR: " ++ show wid ++ " still off after "
                           ++ show attempts ++ " attempt(s); giving up"
            RepairResend -> do
                io $ logTS $ "REPAIR: re-sending frame for " ++ show wid
                let next = FrameRepair pid want (attempts + 1)
                modify $ \s -> s { frameRepairs = M.insert wid next (frameRepairs s) }
                windows id

-- | Convert a (WindowRef, Rectangle) pair to a FrameAssignment.
toFrameAssignment :: (WindowRef, Rectangle) -> FrameAssignment
toFrameAssignment (wr, rect) = FrameAssignment (wrWindowId wr) (wrPid wr) rect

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
                unless (wr `elem` visibleScreenWindows ws') reassertHiddenWindows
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
    let new = WindowRef (wiWindowId winfo) (wiPid winfo)
    isNative <- gets (M.member old . nativeFloats)
    when (not isNative && K.canReplace ws old new) $ do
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

-- | Run something the user asked for and, if it changed the workspace or
-- the window in focus, have the daemon go to the macOS Space that shows the
-- result (see 'Reveal').
revealing :: M () -> M ()
revealing action = do
    let place ws = (W.currentTag ws, W.peek ws)
    before <- gets (place . windowset)
    action
    after <- gets (place . windowset)
    when (after /= before) $ withConnection $ \conn -> io $
        sendCommand conn (Reveal ((\w -> (wrWindowId w, wrPid w)) <$> snd after))

-- | Publish and persist immediately for an explicit user action or a restart.
-- A subsequent deferred save and the exit handler must see this same value.
saveNow :: M ()
saveNow = do
    snap <- currentSnapshot
    ref <- asks latestSnapshot
    io $ writeIORef ref (Just snap) >> saveStateIO snap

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

-- | Path to the serialised state file for transparent restart.
getStateFile :: IO FilePath
getStateFile = (</> "mcmonad.state") <$> getConfigDir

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
