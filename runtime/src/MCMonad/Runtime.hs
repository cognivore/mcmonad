-- | The event loop shared by the minimal and full executables.
module MCMonad.Runtime
    ( launch, minimalConfig, Extensions(..), noExtensions
    , onHiddenWorkspace
    , pairBurst
    , confirmedFocusTarget
    ) where

import Control.Concurrent (myThreadId, threadDelay)
import Control.Monad (forever, guard, unless, void, when)
import Data.IORef (IORef, newIORef, readIORef)
import Data.List (find)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Int (Int32)
import Data.Word (Word32, Word64)
import Data.Time.Clock (getCurrentTime)
import GHC.Clock (getMonotonicTimeNSec)
import System.IO (hWaitForInput)
import System.Environment (getArgs, lookupEnv)
import System.Exit (exitSuccess)
import System.Posix.Signals (Handler(..), installHandler, sigINT, sigTERM)
import qualified XMonad.StackSet as W

import MCMonad.Affinity (placeForRoles)
import qualified MCMonad.Runtime.Action as Action
import MCMonad.Runtime.Config
import MCMonad.Core
import MCMonad.Kernel (canReplace)
import MCMonad.Kernel.Focus
    ( confirmedFocusTarget, onHiddenWorkspace, settlingWindow, suppressFocusEcho, suppressAppEcho )
import MCMonad.IPC
import MCMonad.Runtime.Operations
import MCMonad.Persistence
    ( SerialState(..), serialToWindowSet, partitionPending
    , StateExtras(..), noExtras, pruneExtras, restoreLayouts
    )

-- | The handshake commands precede window enumeration. Once the restored
-- layout is visible, start the extensions before running the user's hook.
-- Only events outside the window manager's protocol are offered to them.
data Extensions = Extensions
    { configure :: [Command]
    , startup :: M ()
    , snapshot :: SnapshotPoint -> M ()
    , onEvent :: Event -> Maybe (M ())
    }

noExtensions :: Extensions
noExtensions = Extensions [] (pure ()) (const (pure ())) (const Nothing)

-- | Connect to mcmonad-core and run a compiled configuration.
launch :: Extensions -> MConfig Layout -> IO ()
launch extensions cfg = do
    args <- getArgs

    -- Print the IPC protocol version and exit. Handled before any IO so
    -- the launcher can probe a binary's protocol stamp without it
    -- attempting to start the WM. Old binaries that don't recognise the
    -- flag will not match the launcher's stamp file check anyway, so
    -- the launcher just falls back to the bundled binary in that case.
    when ("--protocol-version" `elem` args) $ do
        putStrLn (show protocolVersion)
        exitSuccess

    -- 1. Connect to mcmonad-core
    conn <- connectToCore

    -- 2. Wait for Ready event. Whatever else arrives during the startup
    --    handshake is kept and replayed once state exists — see
    --    'waitForEvent'.
    ((), deferred1) <- waitForEvent conn $ \ev -> case ev of
        Ready -> Just ()
        _     -> Nothing

    -- 3. Query screen geometry
    sendCommand conn QueryScreens
    (screens, deferred2) <- waitForEvent conn $ \ev -> case ev of
        ScreensChanged scs -> Just scs
        _                  -> Nothing

    -- 4. Build the hotkey map and register hotkeys
    let keyMap    = mcKeys cfg cfg
        keyList   = Map.toAscList keyMap
        hotkeySpecs = zipWith (\i ((mods, kc), _) -> HotkeySpec i kc mods)
                              [0 ..] keyList
        -- Map from hotkey ID to action, for dispatch in the event loop
        hotkeyIdMap = Map.fromList
                      $ zipWith (\i (_, action) -> (i, action)) [0 ..] keyList
    sendCommand conn (RegisterHotkeys hotkeySpecs)
    mapM_ (sendCommand conn) (configure extensions)

    -- 5. Query existing windows
    sendCommand conn QueryWindows
    (existingWindows, deferred3) <- waitForEvent conn $ \ev -> case ev of
        QueryWindowsResponse ws -> Just ws
        _                       -> Nothing

    -- 6. Check debug mode
    debug <- maybe False (const True) <$> lookupEnv "MCMONAD_DEBUG"
    when debug $ logTS "mcmonad: debug logging enabled (MCMONAD_DEBUG)"

    -- 7. Try to restore from the persisted snapshot. This runs on
    --    EVERY startup (not just --resume), so windows return to
    --    their workspaces across any mcmonad-side restart as long
    --    as the WindowServer is still alive (i.e. the user hasn't
    --    logged out). After logout / reboot, identities don't
    --    match anything and every window goes through the manage
    --    hook — see 'MCMonad.Persistence' for the design. Saved
    --    windows the daemon did not enumerate are held pending, not
    --    dropped (see 'rsPending').
    mSaved <- restoreSnapshot cfg screens existingWindows
    let restored = case mSaved of
            Just r  -> r
            Nothing ->
                let ws = buildInitialWindowSet cfg screens
                in Restored
                    { rsWindowSet   = ws
                    , rsAffinity    = visibleAffinities ws
                    , rsUnmatched   = existingWindows
                    , rsTimers      = []
                    , rsNextTimerId = 1
                    , rsPending     = Map.empty
                    , rsExtras      = noExtras
                    }
        -- Roles come with the geometry; give each role's screen a
        -- workspace of its own before the first layout.
        roles0 = Map.fromList [ (S i, siRole si) | (i, si) <- zip [0 :: Int ..] screens ]
        ws0 = case viewMode cfg of
            Affine  -> placeForRoles (affinity cfg) roles0 Map.empty (mcWorkspaces cfg)
                                     (rsWindowSet restored)
            Classic -> rsWindowSet restored
        unmatchedLives = rsUnmatched restored

    logTS $ "mcmonad: screens "
        ++ unwords [ show i ++ "=" ++ roleName (siRole si) | (i, si) <- zip [0 :: Int ..] screens ]
        ++ (case viewMode cfg of Affine -> " (affine)"; Classic -> " (classic)")

    snapRef  <- newIORef Nothing
    armedRef <- newIORef False
    let mconf = withSnapshotHook (snapshot extensions) $ MConf
                 { connection = conn
                 , layoutDefault = T.pack (show (layoutHook cfg))
                 , latestSnapshot = snapRef
                 , saveArmed = armedRef
                 }
        -- Seed the metadata cache from the daemon's enumeration of
        -- live windows. After a Haskell-only restart, this covers
        -- both restored windows (already in ws0) and new windows that
        -- will go through the manage hook a few lines below — the
        -- manage hook re-inserts but it's idempotent.
        seededMetadata = Map.fromList
            [ (WindowRef (wiWindowId wi) (wiPid wi), metadataFromInfo wi)
            | wi <- existingWindows
            ]
        mst0  = MState { windowset = ws0
                       , mapped = Set.empty
                       -- What each screen shows now wins over what was
                       -- learned before; the rest is the learned history.
                       , learnedAffinity = Map.union (rsAffinity restored)
                                               (seLearnedAffinity (rsExtras restored))
                       , inputMode = "default"
                       , sticky = Set.empty
                       , scratchpads = Map.empty
                       , scratchpadRects = Map.empty
                       , pendingScratchpad = Nothing
                       , windowRects = Map.empty
                       , warpOnSwitch = mouseWarping cfg
                       , focusFollows = focusFollowsMouse cfg
                       , affinityRules = affinity cfg
                       , workspaceViewMode = viewMode cfg
                       , workspaceOrder = mcWorkspaces cfg
                       , screenRoles = roles0
                       , lastOnRole = Map.empty
                       , windowMetadata = seededMetadata
                       , debugOverlays = False
                       , ignoredWindows = Set.empty
                       , frameRepairs = Map.empty
                       , parkRetries = Map.empty
                       , nativeFloats = seNativeFloats (rsExtras restored)
                       , lastSaveAt = Nothing
                       , timers = rsTimers restored
                       , nextTimerId = rsNextTimerId restored
                       , focusIntent = Nothing
                       , pendingFocusQueries = []
                       , pendingWorkspaceFocus = Nothing
                       , suppressFrontAppUntil = Nothing
                       , emptyWorkspaceGuardUntil = Nothing
                       , unmanagedOrigin = Map.empty
                       , reclaimOrigin  = Map.empty
                       , pendingRestore = rsPending restored
                       }

    let deferred = deferred1 ++ deferred2 ++ deferred3
        -- Install handlers inside the scope owning final persistence.
        -- A stop during a layout or a user hook must reach that scope.
        launchAction = do
            mainThread <- myThreadId
            let stopOnSignal = Action.requestStop mainThread
            _ <- installHandler sigTERM (Catch stopOnSignal) Nothing
            _ <- installHandler sigINT  (Catch stopOnSignal) Nothing
            void $ runM mconf mst0 $ do
                mapM_ (\wi -> manageSilent wi (manageHook cfg)) unmatchedLives
                windows id
                startup extensions
                userCodeDef () (startupHook cfg)
                let dispatch = handleEvent extensions debug cfg hotkeyIdMap
                eventLoop (userCodeDef () . dispatch) deferred
    Action.runUntilStopped launchAction (flushSnapshot snapRef)

-- | Write the mirrored snapshot one last time. Runs on every way out of
-- the event loop: a stop signal (see 'launch'), the daemon's socket
-- closing under us, an uncaught error. The launcher stops the daemon
-- first and the brain second on every deploy, so the socket-closed
-- path is the common one.
flushSnapshot :: IORef (Maybe StateSnapshot) -> IO ()
flushSnapshot ref = do
    m <- readIORef ref
    case m of
        Nothing   -> return ()
        Just snap -> do
            saveStateIO snap
            logTS "mcmonad: final state written"

-- | What 'restoreSnapshot' rebuilds from the saved state.
data Restored = Restored
    { rsWindowSet   :: WindowSet
      -- ^ The saved layout, holding exactly the saved windows the daemon
      -- confirmed alive.
    , rsAffinity    :: Map.Map String ScreenId
    , rsUnmatched   :: [WindowInfo]
      -- ^ Live windows that appear nowhere in the saved state — they go
      -- through the manage hook.
    , rsTimers      :: [Timer]
    , rsNextTimerId :: Int
    , rsPending     :: Map.Map WindowRef (PendingWindow WindowRef)
      -- ^ Saved windows the daemon did not enumerate but whose process
      -- is still running. Held out of the 'WindowSet' with their saved
      -- placement, and put back the moment the daemon reports them
      -- ('MCMonad.Operations.restorePlacement').
    , rsExtras      :: StateExtras
      -- ^ State saved beside the main file, cut down to the workspaces and
      -- windows this restore produced (confirmed or pending).
    }

-- | Try to restore a previous snapshot. Returns 'Nothing' when no save
-- file exists (or it is unreadable — see 'loadStateIO').
--
-- Identity is exact 'WindowRef' equality: a saved window is live iff
-- its @(wid, pid)@ pair appears in the window list mcmonad-core just
-- enumerated. This is correct for every mcmonad-side restart (Mod-q,
-- daemon kick, launchd restart) and intentionally collapses to "fresh
-- start" after logout / reboot, where no IDs match by construction and
-- the manage hook does all the work.
--
-- A saved window that is /absent/ from the enumeration is not thereby
-- dead. The enumeration is one instant's answer from SkyLight and AX,
-- and it has been empty for a daemon restarted while the display was
-- asleep (2026-08-28) — under the old "absent means stale" rule that
-- one answer erased every workspace assignment. The only positive
-- evidence available here is process liveness: a window cannot outlive
-- its process, so saved windows whose pid is gone are dropped, and all
-- others are held pending with their saved placement until the daemon
-- reports them or reports them destroyed.
restoreSnapshot
    :: MConfig Layout
    -> [ScreenInfo]
    -> [WindowInfo]
    -> IO (Maybe Restored)
restoreSnapshot cfg screens existingWindows = do
    mSaved <- loadStateIO
    case mSaved of
        Nothing -> return Nothing
        Just savedRaw -> do
            extrasRaw <- loadExtrasIO
            -- A saved workspace this config does not have cannot be
            -- rebuilt, and its windows are about to be treated as new and
            -- placed on the current workspace. That is right after a
            -- deliberate rename and a disaster when the wrong config is
            -- running (the bundled default started in place of the
            -- user's own). Either way the first save replaces the file,
            -- so keep what it said.
            let lost = [ tag | (tag, Just _) <- ssStacks savedRaw
                             , tag `notElem` mcWorkspaces cfg ]
            unless (null lost) $ do
                logTS $ "mcmonad: WARNING: the saved state has windows on "
                    ++ show (length lost) ++ " workspace(s) this config does not define; "
                    ++ "their windows will be placed as new"
                keepStateCopy ".unknown-workspaces"
            let validTags = Set.fromList (mcWorkspaces cfg)
                saved     = filterToValidTags validTags savedRaw
                screenTuples =
                    [ (S i, SD (siFrame si))
                    | (i, si) <- zip [0 :: Int ..] screens
                    ]
                ws0 = restoreLayouts (layoutHook cfg) (seLayouts extrasRaw) $ serialToWindowSet
                        (layoutHook cfg)
                        (mcWorkspaces cfg)
                        screenTuples
                        saved
                liveSet = Set.fromList
                    [ WindowRef (wiWindowId wi) (wiPid wi)
                    | wi <- existingWindows
                    ]
                -- Confirmed windows stay; the rest leave the WindowSet
                -- (the full 'W.delete', so their floating entries go
                -- too) and are remembered with their placement.
                (ws, absent) = partitionPending liveSet ws0
                -- Live windows we don't have in the saved set go
                -- through the manage hook.
                inWs wi =
                    let wr = WindowRef (wiWindowId wi) (wiPid wi)
                    in W.member wr ws
                unmatched = filter (not . inWs) existingWindows
                aff = Map.fromList
                        [ (tag, S n)
                        | (tag, n) <- ssAffinity saved
                        , Set.member tag validTags
                        ]
            -- One liveness check per distinct pid among the absent
            -- windows; a dead pid retires all of its windows.
            let pids = Set.toList (Set.fromList (map wrPid (Map.keys absent)))
            liveness <- Map.fromList <$> mapM (\p -> (,) p <$> pidAlive p) pids
            let alive w  = Map.findWithDefault False (wrPid w) liveness
                pending  = Map.filterWithKey (\w _ -> alive w) absent
                dead     = Map.size absent - Map.size pending
            logTS $
                "mcmonad: restored "
                ++ show (length (W.allWindows ws))
                ++ " window(s); " ++ show (Map.size pending)
                ++ " pending (saved, not enumerated yet); "
                ++ show dead ++ " dead (process gone); "
                ++ show (length unmatched) ++ " new"
            when (null (W.allWindows ws) && not (Map.null pending)) $
                logTS
                    "mcmonad: the daemon enumerated none of the saved \
                    \windows; holding every placement until they are reported"
            return $ Just Restored
                { rsWindowSet   = ws
                , rsAffinity    = aff
                , rsUnmatched   = unmatched
                , rsTimers      = ssTimers saved
                , rsNextTimerId = ssNextTimerId saved
                , rsPending     = pending
                , rsExtras      = pruneExtras validTags
                    (Set.fromList (W.allWindows ws) `Set.union` Map.keysSet pending)
                    extrasRaw
                }
  where
    -- A saved snapshot may carry workspace tags that don't exist in
    -- the current config (the user renamed a workspace). Drop them
    -- so 'serialToWindowSet' doesn't try to materialise a workspace
    -- it can't sensibly produce.
    filterToValidTags
        :: Set.Set String
        -> SerialState WindowRef
        -> SerialState WindowRef
    filterToValidTags valid saved = saved
        { ssStacks =
            [ entry
            | entry@(tag, _) <- ssStacks saved
            , Set.member tag valid
            ]
        , ssCurrentTag =
            if Set.member (ssCurrentTag saved) valid
                then ssCurrentTag saved
                else case [ t | (t, _) <- ssStacks saved, Set.member t valid ] of
                    (t:_) -> t
                    []    -> ssCurrentTag saved   -- empty WindowSet anyway
        , ssAffinity =
            [ pair | pair@(tag, _) <- ssAffinity saved, Set.member tag valid ]
        }

-- ---------------------------------------------------------------------------
-- Initialisation helpers

-- | Block until an event the projection accepts arrives. Every other
-- event that arrived first is returned too, in order, so the caller can
-- replay it once state exists. The old per-message waiters discarded
-- those: a 'ScreensChanged' or a sweep-adopted 'WindowCreated' landing
-- during the startup handshake was simply lost.
waitForEvent :: Connection -> (Event -> Maybe a) -> IO (a, [Event])
waitForEvent conn pick = go []
  where
    go acc = do
        ev <- readEvent conn
        case pick ev of
            Just x  -> return (x, reverse acc)
            Nothing -> go (ev : acc)

-- | Build the initial 'WindowSet' from config and screen info.
buildInitialWindowSet :: MConfig Layout -> [ScreenInfo] -> WindowSet
buildInitialWindowSet cfg screens =
    W.StackSet
        { W.current  = currentSc
        , W.visible  = visibleScs
        , W.hidden   = hiddenWSs
        , W.floating = Map.empty
        }
  where
    workspaces' = mcWorkspaces cfg
    layout'     = layoutHook cfg
    screenList  = zip [0 :: Int ..] screens

    -- Pair each screen with a workspace; remaining workspaces are hidden
    (visibleWS, hiddenWS) = splitAt (max 1 (length screenList)) workspaces'

    mkWorkspace tag = W.Workspace tag layout' Nothing

    -- Current (focused) screen -- always the first
    currentSc = case (visibleWS, screenList) of
        (tag:_, (sid, si):_) ->
            W.Screen (mkWorkspace tag) (S sid) (SD (siFrame si))
        _ -> error "mcmonad: no workspaces or no screens — cannot start"

    -- Other visible screens
    visibleScs =
        [ W.Screen (mkWorkspace tag) (S sid) (SD (siFrame si))
        | (tag, (sid, si)) <- zip (drop 1 visibleWS) (drop 1 screenList)
        ]

    -- Hidden workspaces (not displayed on any screen)
    hiddenWSs = map mkWorkspace hiddenWS

-- ---------------------------------------------------------------------------
-- Event loop

-- | The main event loop: replay the events deferred during startup,
-- then read events from the Swift daemon and dispatch forever.
eventLoop :: (Event -> M ()) -> [Event] -> M ()
eventLoop dispatch deferred = do
    mapM_ dispatch deferred
    forever $ do
        let next = withConnection (io . readEvent) >>= tryCollapseBurst >>= mapM_ dispatch
        pending <- gets pendingWorkspaceFocus
        case pending of
            Nothing -> next
            Just check -> do
                now <- io getMonotonicTimeNSec
                let due = checkAfterNS check
                if now >= due then do
                    modify $ \s -> s { pendingWorkspaceFocus = Nothing }
                    let target = checkTarget check
                    queryNativeFocus $ \actual -> do
                        ws <- gets windowset
                        when (actual == target && W.member actual ws) $
                            focusWindowAnywhere actual
                else do
                    -- Wait only for readability. Timing out a partial line
                    -- read would lose its prefix. Check the monotonic deadline
                    -- again after each event, even on a busy socket.
                    let ms = fromIntegral ((due - now + 999_999) `div` 1_000_000)
                    ready <- withConnection $ \c -> io $ hWaitForInput (connHandle c) ms
                    when ready next

-- | How long to wait, after a 'WindowCreated' or 'WindowDestroyed' for
-- a tracked pid, to see whether the complementary half of a same-pid
-- pair is arriving right behind it (an app swapping a window's
-- identity under the hood — observed both destroy-first and
-- create-first) before treating the trigger on its own. Comfortably
-- covers the single/low-double-digit millisecond gap observed between
-- such a pair. Every other event is dispatched immediately as before.
burstDrainDelayMicros :: Int
burstDrainDelayMicros = 30000

-- | The pid a create or destroy event belongs to, resolved against a
-- single 'WindowSet' snapshot taken before anything in the current
-- batch has been dispatched — valid for the trigger event and
-- everything drained behind it alike, whichever type arrived first.
eventPid :: W.StackSet String l WindowRef ScreenId ScreenDetail -> Event -> Maybe Int32
eventPid _  (WindowCreated wi)  = Just (wiPid wi)
eventPid ws (WindowDestroyed w) = wrPid <$> findByWindowId w (W.allWindows ws)
eventPid _  _                   = Nothing

-- | Look for a pairing for 'evt' and, if found, act on it directly via
-- 'handleManagedReplacement'. Returns the events that still need
-- ordinary dispatch: empty when a pairing fully handled things, or
-- 'evt' plus everything drained while looking for one (in original
-- order) when nothing paired — including when 'evt' itself has no
-- resolvable pid, in which case nothing is drained at all.
--
-- A native float is never replaced in place. Its frame was its
-- application's choice for that window, and a popup that closes as its
-- application opens a full window is the same burst as a window changing
-- identity: the window would be given the popup's place and size. Closing
-- a float reflows no tiles, so there is nothing to collapse either.
tryCollapseBurst :: Event -> M [Event]
tryCollapseBurst evt = do
    ws <- gets windowset
    case eventPid ws evt of
        Nothing  -> return [evt]
        Just pid -> do
            batch <- withConnection $ \conn -> io $ do
                threadDelay burstDrainDelayMicros
                drainReadyEvents conn
            natives <- gets nativeFloats
            case pairBurst ws pid (evt : batch) of
                Just (oldRef, winfo, leftover) | Map.notMember oldRef natives -> do
                    userCodeDef () $ handleManagedReplacement oldRef winfo
                    return leftover
                _ -> return (evt : batch)

-- | Pair up a same-pid burst. Given the pid and the trigger followed by
-- everything drained behind it, returns the old window and the new
-- window's info when exactly one create and one destroy for that pid are
-- present and the destroyed window is known, together with the events
-- not consumed by the pairing.
pairBurst :: W.StackSet String l WindowRef ScreenId ScreenDetail -> Int32 -> [Event] -> Maybe (WindowRef, WindowInfo, [Event])
pairBurst ws pid events =
    case (creates, destroys) of
        ([WindowCreated winfo], [WindowDestroyed wid]) -> do
            oldRef <- findByWindowId wid (W.allWindows ws)
            guard (canReplace ws oldRef (WindowRef (wiWindowId winfo) (wiPid winfo)))
            return (oldRef, winfo, filter (not . isPaired) events)
        _ -> Nothing
  where
    isCreateForPid e = case e of
        WindowCreated wi -> wiPid wi == pid
        _                -> False
    isDestroyForPid e = case e of
        WindowDestroyed{} -> eventPid ws e == Just pid
        _                 -> False
    isPaired e = isCreateForPid e || isDestroyForPid e
    creates  = filter isCreateForPid events
    destroys = filter isDestroyForPid events

-- | Dispatch a single event from the Swift daemon.
handleEvent :: Extensions -> Bool -> MConfig Layout -> Map.Map Int (M ()) -> Event -> M ()
handleEvent extensions debug cfg hotkeyIdMap evt = do
    when debug $ io $ logTS $ "EVENT: " ++ eventLogSummary evt
    case evt of
        WindowCreated winfo -> do
            -- Whatever 'emptyWorkspaceGuardUntil' was waiting for has
            -- shown up; a 'FrontAppChanged' bounce no longer needs the
            -- extra scrutiny (see 'handleFrontAppChanged').
            modify $ \s -> s { emptyWorkspaceGuardUntil = Nothing }
            -- A window whose place is already known goes back to it; only
            -- genuinely new windows meet the manage hook.
            restored <- restorePlacement winfo
            unless restored $ do
                manage winfo (manageHook cfg)
                -- Register as named scratchpad if one is pending
                pending <- gets pendingScratchpad
                whenJust pending $ \name -> do
                    let wr = WindowRef (wiWindowId winfo) (wiPid winfo)
                    modify $ \s -> s
                        { scratchpads = Map.insert name wr (scratchpads s)
                        , pendingScratchpad = Nothing
                        }
                    -- Float the scratchpad window
                    windows (W.float wr (W.RationalRect 0.1 0.05 0.8 0.6))

        WindowTitleChanged wid pid title -> do
            let wr = WindowRef wid pid
            meta <- gets windowMetadata
            when (maybe False ((/= title) . wmTitle) (Map.lookup wr meta)) $ do
                modify $ \s -> s { windowMetadata = Map.adjust (\m -> m { wmTitle = title }) wr (windowMetadata s) }
                notifySnapshot WindowSnapshot

        WindowDestroyed wid -> do
            forgetPending wid
            modify $ \s -> s { frameRepairs = Map.delete wid (frameRepairs s) }
            ws <- gets windowset
            ignored <- gets ignoredWindows
            -- An ignored window is never in 'W.allWindows', so it has to
            -- be searched for separately or its destroy is silently
            -- dropped and 'unmanage' never runs to clear it.
            let mref = findByWindowId wid (W.allWindows ws ++ Set.toList ignored)
            whenJust mref $ \wref -> unmanage wref

        WindowFrameDefied wid pid want actual ->
            repairFrame wid pid want actual

        WindowFrameChanged wid rect -> do
            -- A window still awaiting a size repair re-checks on each frame change.
            reps <- gets frameRepairs
            whenJust (Map.lookup wid reps) $ \r ->
                repairFrame wid (frPid r) (frWant r) rect
            -- SkyLight frame-change events fire constantly (including from our
            -- own SetFrames); drag completion is handled by the explicit
            -- WindowDragCompleted event below. The one report we act on: a
            -- window that should be parked showing up with an on-screen
            -- frame. macOS un-parks every hidden window in one silent sweep
            -- during native-fullscreen Space transitions (no move events for
            -- the sweep itself), so a single straggler's drift report
            -- triggers a full re-park, not a one-window fix.
            ws <- gets windowset
            mappedSet <- gets mapped
            natives <- gets nativeFloats
            case findByWindowId wid (W.allWindows ws) of
                Just wref | not (Set.member wref mappedSet)
                          , not (frameIsParked (map (screenRect . W.screenDetail) (W.screens ws)) rect)
                    -> do
                        now <- io getCurrentTime
                        asked <- gets (Map.lookup wref . parkRetries)
                        whenJust (parkRetry now asked) $ \retries -> do
                            modify $ \s -> s { parkRetries = Map.insert wref retries (parkRetries s) }
                            reassertHiddenWindows
                Just wref | Set.member wref mappedSet
                          , Map.member wref natives
                    -> do
                        -- Native floats never get a SetFrames from us, so
                        -- this is the only record of where it actually is
                        -- -- used to restore it on the next show (see
                        -- 'nativeFloats').
                        modify $ \s -> s
                            { nativeFloats = Map.insert wref rect (nativeFloats s) }
                        -- A native float is a real native window: the user
                        -- drags it by its own title bar, no Option held, so
                        -- 'WindowDragCompleted' (Option-drag only) never
                        -- fires for it. This is the only signal that it
                        -- landed on another screen -- reassign it to that
                        -- screen's current workspace so it isn't left a
                        -- member of a workspace it's no longer visually on.
                        whenJust (crossedScreenTag wref rect ws) $ \dropTag ->
                            windows (W.shiftWin dropTag wref)
                _   -> return ()

        WindowDragCompleted wid pid rect -> do
            -- User finished an Option+drag move/resize. Auto-float the
            -- window at its new absolute position, and -- if the drop
            -- landed on a different screen -- reassign it to that
            -- screen's current workspace. Without the reassignment, a
            -- window dragged across screens stayed a member of its old
            -- (now not-shown-there) workspace: visually on the new
            -- screen, but absent from that workspace's window list and
            -- confusing every subsequent focus/workspace-switch command
            -- that keys off 'windowset' membership.
            let wr = WindowRef wid pid
            ws <- gets windowset
            when (W.member wr ws) $ do
                let dropScreen = screenAt rect ws
                    dropTag    = W.tag (W.workspace dropScreen)
                    screenR    = screenRect (W.screenDetail dropScreen)
                    rx = toRational ((rect_x rect - rect_x screenR) / rect_w screenR)
                    ry = toRational ((rect_y rect - rect_y screenR) / rect_h screenR)
                    rw = toRational (rect_w rect / rect_w screenR)
                    rh = toRational (rect_h rect / rect_h screenR)
                windows (W.float wr (W.RationalRect rx ry rw rh) . W.shiftWin dropTag wr)

        FocusedWindowChanged wid pid -> do
            -- A window on a screen goes through the focus-intent
            -- classifier. A window on a hidden workspace would bring that
            -- workspace on screen, which needs more than the event's word.
            ws0 <- gets windowset
            let wr0 = WindowRef wid pid
            if onHiddenWorkspace ws0 wr0
                then followHiddenIfConfirmed wr0
                else unlessFocusGuarded $ handleFocusedWindowChanged wid pid
            -- A should-be-hidden window receiving AX focus means the
            -- user reached it on screen — it drifted (fullscreen-
            -- transition sweep, app self-move) and is lying around as
            -- a "background". FrontAppChanged below heals cross-app
            -- clicks; this covers a drifted window of the app that is
            -- already frontmost. Also fires on macOS' post-switch
            -- focus bounces for freshly hidden windows, where it is a
            -- cheap no-op (the daemon skips windows already parked).
            ws <- gets windowset
            mappedSet <- gets mapped
            case findByWindowId wid (W.allWindows ws) of
                Just wref | not (Set.member wref mappedSet) ->
                    reassertHiddenWindows
                _ -> return ()

        FocusedWindowQueryResponse wid pid -> do
            -- Answer to our own 'QueryFocusedWindow'; run whatever the
            -- caller (e.g. 'MCMonad.Operations.jumpToActiveWindow',
            -- 'MCMonad.Operations.kill', or this module's own
            -- 'confirmFrontAppChange') queued for it.
            answerFocusQuery (Just (WindowRef wid pid))

        FocusedWindowQueryEmpty ->
            -- macOS has no focused window to report. The caller that asked
            -- gets no answer, and its place in the queue is released.
            answerFocusQuery Nothing

        FrontAppChanged pid -> handleFrontAppChanged pid

        MouseEnteredWindow wid pid ->
            when (focusFollowsMouse cfg) $ do
                ws <- gets windowset
                fi <- gets focusIntent
                now <- io getCurrentTime
                -- Rearranging windows underneath a stationary cursor fires
                -- enter events too. A real entry must name the exact visible
                -- window, even if macOS has since reused a window number.
                unless (settlingWindow now (WindowRef wid pid) fi) $
                    whenJust (resolveFocusedWindow wid pid ws) (windows . const)

        UserMouseDown ->
            -- A physical click happened somewhere on the system. This
            -- is the only signal that reliably distinguishes user
            -- intent from macOS' AX bounce echoes after a 'FocusWindow'
            -- IPC command, so disarm 'focusIntent' unconditionally and
            -- let the next AX / NSWorkspace event flow through to
            -- the exact-window focus paths normally. Same
            -- reasoning disarms 'emptyWorkspaceGuardUntil': an actual
            -- click always wins over the extra scrutiny it adds.
            modify $ \s -> s { focusIntent = Nothing, emptyWorkspaceGuardUntil = Nothing
                             , suppressFrontAppUntil = Nothing, pendingWorkspaceFocus = Nothing }

        ScreensChanged scs ->
            rescreen scs

        HotkeyPressed hid ->
            case Map.lookup hid hotkeyIdMap of
                Just action -> revealing action
                Nothing     -> return ()

        -- Events that arrive during init or are not actionable
        Ready                   -> return ()
        QueryWindowsResponse _  -> return ()
        QueryScreensResponse _  -> return ()

        IgnoredEvent _ ->
            -- IPC protocol skew: a wire message we couldn't decode.
            -- Logged once per occurrence so the user notices, but
            -- does not crash the loop. Most often hit when a
            -- Mod-q-compiled binary is older than the running
            -- mcmonad-core; the launcher's protocol-version stamp
            -- check should normally prevent that pairing, but this
            -- is the defence-in-depth.
            io $ logTS $
                "mcmonad: ignoring unknown wire message (peer text withheld for privacy)"

        _ -> whenJust (onEvent extensions evt) id

-- ---------------------------------------------------------------------------
-- Focus event dispatch

-- | Follow a visible window only after ruling out our own focus and frame
-- echoes. Crossing workspaces also needs the delayed AX confirmation.
handleFocusedWindowChanged :: Word32 -> Int32 -> M ()
handleFocusedWindowChanged wid pid = do
    fi <- gets focusIntent
    now <- io getCurrentTime
    let target = WindowRef wid pid
    unless (suppressFocusEcho now target fi) $ do
        modify $ \s -> s { focusIntent = Nothing }
        ws <- gets windowset
        whenJust (resolveFocusedWindow wid pid ws) $ \ws' ->
            if W.currentTag ws' == W.currentTag ws
                then windows (const ws')
                else considerNativeFocus target

-- | A window on a hidden workspace reported focus. Following it brings
-- that workspace on screen, so the event alone is not enough:
--
--   * inside the settle window it is the echo of our own park (parked
--     windows are part of the settling set) and is ignored;
--   * otherwise macOS is asked which window is focused, and the workspace
--     is brought up only if it names this one. Applications re-announce
--     windows that are nowhere near the front; a genuine switch (an app
--     switch landing on a parked window, a link opening in a browser on
--     another workspace) is confirmed by the same question.
--
-- The workspace comes up on its own screen ('focusWindowAnywhere').
followHiddenIfConfirmed :: WindowRef -> M ()
followHiddenIfConfirmed wr = do
    fi  <- gets focusIntent
    now <- io getCurrentTime
    unless (settlingWindow now wr fi) $ unlessFocusGuarded $ considerNativeFocus wr

-- An exact native focus notification can precede the destroy for the
-- window being closed. Keep the old workspace active during this interval
-- so unmanage can select its survivor. A genuine switch is confirmed
-- against current AX focus when the interval expires. Duplicate AX and
-- front-app notifications share one deadline.
considerNativeFocus :: WindowRef -> M ()
considerNativeFocus target = do
    ws <- gets windowset
    whenJust (W.findTag target ws) $ \tag ->
        if tag == W.currentTag ws
            then when (W.peek ws /= Just target) $ focusWindowAnywhere target
            else do
                pending <- gets pendingWorkspaceFocus
                unless (fmap checkTarget pending == Just target) $ do
                    now <- io getMonotonicTimeNSec
                    modify $ \s -> s { pendingWorkspaceFocus =
                        Just (WorkspaceFocusCheck target (now + closeNotificationGraceNS)) }

-- The recorded front-app handoff preceded destruction by roughly 100 ms.
closeNotificationGraceNS :: Word64
closeNotificationGraceNS = 250_000_000

-- | Hand the daemon's answer to the oldest outstanding
-- 'queryFocusedWindow' caller. Answers arrive one per query, in order.
answerFocusQuery :: Maybe WindowRef -> M ()
answerFocusQuery answer = do
    pending <- gets pendingFocusQueries
    case pending of
        []       -> return ()
        (f:rest) -> do
            modify $ \s -> s { pendingFocusQueries = rest }
            whenJust answer f

handleFrontAppChanged :: Int32 -> M ()
handleFrontAppChanged pid = unlessFocusGuarded (handleFrontAppChangedGenuine pid)

unlessFocusGuarded :: M () -> M ()
unlessFocusGuarded action = do
    now <- io getCurrentTime
    suppressUntil <- gets suppressFrontAppUntil
    guardUntil <- gets emptyWorkspaceGuardUntil
    unless (any (shouldSuppressFrontApp now) [suppressUntil, guardUntil]) action

handleFrontAppChangedGenuine :: Int32 -> M ()
handleFrontAppChangedGenuine pid = do
    fi <- gets focusIntent
    now <- io getCurrentTime
    unless (suppressAppEcho now pid fi) $ do
        modify $ \s -> s { focusIntent = Nothing }
        confirmFrontAppChange pid

-- | Ask whether macOS genuinely has an AX-focused window for @pid@ right
-- now before following its 'FrontAppChanged' — mirrors AeroSpace's own
-- 'getNativeFocusedWindow', which requires the same before following a
-- focus change. NSWorkspace can report an app as frontmost moments
-- before that app actually has a focused window (most visibly during a
-- slow app launch, where frontmost briefly reverts to whatever was
-- active before); following the bare notification reads that as a
-- deliberate switch. Reuses 'MCMonad.Operations.queryFocusedWindow'
-- (also used by 'MCMonad.Operations.kill' and
-- 'MCMonad.Operations.jumpToActiveWindow') rather than a second
-- query/response channel; only follows if the confirmed window's pid
-- still matches the one that was reported.
--
-- Also re-checks both suppression guards at response time, not only at
-- the 'handleFrontAppChanged' dispatch that triggered this query: an app
-- quitting on its own (not via 'MCMonad.Operations.kill') can report
-- 'FrontAppChanged' for the previous app an instant *before* its window
-- actually closes, so the guard a closing-to-empty 'windows' call arms
-- may only land while this query is still in flight. Without this
-- recheck, the query resolves after that -- genuinely confirming the
-- previous app's window, since it really is frontmost by then -- and
-- follows it anyway, missing the guard entirely.
confirmFrontAppChange :: Int32 -> M ()
confirmFrontAppChange pid = queryNativeFocus $ \wr ->
    when (wrPid wr == pid) (applyFrontAppChange wr)

-- The reply belongs to the workspace and focus that asked. A navigation
-- or close while it was in flight supersedes it.
queryNativeFocus :: (WindowRef -> M ()) -> M ()
queryNativeFocus follow = unlessFocusGuarded $ do
    let origin ws = (W.currentTag ws, W.peek ws)
    before <- gets (origin . windowset)
    queryFocusedWindow $ \actual -> unlessFocusGuarded $ do
        after <- gets (origin . windowset)
        when (before == after) $ follow actual

-- | Follow a confirmed app switch: @focused@ is the window macOS says is
-- focused, and it belongs to the app that came to the front.
applyFrontAppChange :: WindowRef -> M ()
applyFrontAppChange focused = do
    ws <- gets windowset
    -- The AX query refined the PID-only notification into an exact,
    -- currently focused WindowRef. Preserve that fact all the way into
    -- the transition: choosing another window by PID here made the result
    -- depend on StackSet order when an app had windows on several screens.
    -- focusWindowAnywhere handles both displayed and hidden workspaces and
    -- keeps affinity placement as the one authoritative focus policy.
    whenJust (confirmedFocusTarget focused ws) considerNativeFocus
    -- The first front-app change after a native-fullscreen Space
    -- transition is the earliest reliable moment to heal the silent
    -- un-park sweep (see the WindowFrameChanged handler) — the sweep
    -- itself emits nothing. Only reached on a genuine external app
    -- switch (the echo of mcmonad's own focus command short-circuits
    -- above), so this no longer fires on every ordinary switch: one
    -- that already just ran its own hide pass a moment earlier, whose
    -- windows have not always finished settling into their parked
    -- frame yet, making the "already parked" skip in executeHideWindows
    -- miss and re-send a real, visible second park sweep for no reason.
    reassertHiddenWindows

-- ---------------------------------------------------------------------------
-- Helpers

-- | Find a WindowRef by its CGWindowID in a list.
findByWindowId :: Word32 -> [WindowRef] -> Maybe WindowRef
findByWindowId wid = find (\w -> wrWindowId w == wid)
