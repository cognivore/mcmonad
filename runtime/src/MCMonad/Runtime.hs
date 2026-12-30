-- | The event loop shared by the minimal and full executables.
module MCMonad.Runtime
    ( launch, launchMinimal, minimalConfig, Extensions(..), noExtensions
    , onHiddenWorkspace
    , pairBurst
    , confirmedFocusTarget
    ) where

import Control.Concurrent (myThreadId, threadDelay)
import Control.Exception (bracket)
import Control.Monad (forever, guard, unless, void, when)
import Data.IORef (newIORef)
import Data.List (find)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Int (Int32)
import Data.Word (Word32, Word64)
import Data.Time.Clock (getCurrentTime)
import GHC.Clock (getMonotonicTimeNSec)
import System.IO (hClose)
import System.Environment (getArgs, lookupEnv)
import System.Exit (die, exitSuccess)
import System.Posix.Signals (Handler(..), installHandler, sigINT, sigTERM)
import qualified XMonad.StackSet as W

import qualified MCMonad.Runtime.Action as Action
import MCMonad.Runtime.Config
import MCMonad.Core
import MCMonad.Kernel (canReplace)
import MCMonad.Kernel.Focus
    ( confirmedFocusTarget, onHiddenWorkspace, settlingWindow, suppressFocusEcho, suppressAppEcho )
import MCMonad.IPC
import MCMonad.Runtime.Operations
import MCMonad.Runtime.Profile (Profile(..))
import qualified MCMonad.Runtime.Restore as Restore
import MCMonad.Runtime.StateFile (flushSnapshot)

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
launch = launchWith Desktop

-- | Only the standalone tiler owns minimal.state. A desktop configuration
-- with no extensions still belongs to the desktop profile.
launchMinimal :: IO ()
launchMinimal = launchWith Minimal noExtensions minimalConfig

launchWith :: Profile -> Extensions -> MConfig Layout -> IO ()
launchWith profile extensions cfg = do
    -- A bad replacement must fail its protocol probe without contacting
    -- the daemon or touching the running configuration's saved state.
    initialize <- either (die . show) pure (Restore.prepare profile cfg)
    args <- getArgs
    when ("--protocol-version" `elem` args) $ do
        putStrLn (show protocolVersion)
        exitSuccess

    -- 1. Connect to mcmonad-core
    bracket connectToCore (hClose . connHandle) (runConnected profile extensions cfg initialize)

runConnected :: Profile -> Extensions -> MConfig Layout -> Restore.Initialize -> Connection -> IO ()
runConnected profile extensions cfg initialize conn = do
    reader <- newEventReader conn

    -- 2. Wait for Ready. Replay other events once state exists.
    deferred1 <- awaitReady reader

    -- 3. Query screen geometry
    sendCommand conn QueryScreens
    (screens, deferred2) <- awaitScreens reader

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
    (existingWindows, deferred3) <- awaitWindows reader

    -- 6. Check debug mode
    debug <- maybe False (const True) <$> lookupEnv "MCMONAD_DEBUG"
    when debug $ logTS "mcmonad: debug logging enabled (MCMONAD_DEBUG)"

    -- 7. Restore confirmed placements before managing newly seen windows.
    (mst0, unmatchedLives) <- initialize screens existingWindows
    snapRef  <- newIORef Nothing
    armedRef <- newIORef False
    let mconf = withStateProfile profile $ withSnapshotHook (snapshot extensions) $ MConf
                 { connection = conn
                 , layoutDefault = T.pack (show (layoutHook cfg))
                 , latestSnapshot = snapRef
                 , saveArmed = armedRef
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
                eventLoop reader (userCodeDef () . dispatch) deferred
    Action.runUntilStopped launchAction (flushSnapshot mconf)

-- ---------------------------------------------------------------------------
-- Event loop

-- | The main event loop: replay the events deferred during startup,
-- then read events from the Swift daemon and dispatch forever.
eventLoop :: EventReader -> (Event -> M ()) -> [Event] -> M ()
eventLoop reader dispatch deferred = do
    mapM_ dispatch deferred
    forever $ do
        let deliver event = tryCollapseBurst reader event >>= mapM_ dispatch
        pending <- gets pendingWorkspaceFocus
        case pending of
            Nothing -> io (readEvent reader) >>= deliver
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
                    -- A partial event must not postpone the focus query.
                    event <- io (readEventBefore reader due)
                    mapM_ deliver event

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
tryCollapseBurst :: EventReader -> Event -> M [Event]
tryCollapseBurst reader evt = do
    ws <- gets windowset
    case eventPid ws evt of
        Nothing  -> return [evt]
        Just pid -> do
            batch <- io $ do
                threadDelay burstDrainDelayMicros
                drainReadyEvents reader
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
            moving <- gets movingNatives
            let parked = frameIsParked (map (screenRect . W.screenDetail) (W.screens ws)) rect
            case findByWindowId wid (W.allWindows ws) of
                Just wref | not (Set.member wref mappedSet)
                          , not parked
                    -> do
                        now <- io getCurrentTime
                        asked <- gets (Map.lookup wref . parkRetries)
                        whenJust (parkRetry now asked) $ \retries -> do
                            modify $ \s -> s { parkRetries = Map.insert wref retries (parkRetries s) }
                            reassertHiddenWindows
                Just wref | Set.member wref mappedSet
                          , Map.member wref natives
                          , not parked
                          , let crossed = crossedScreenTag wref rect ws
                          , Set.notMember wref moving || crossed == Nothing
                    -> do
                        -- Ignore a delayed park or the old display's frame
                        -- during a move. Otherwise remember the app's own
                        -- position and follow title-bar drags across screens.
                        modify $ \s -> s
                            { nativeFloats = Map.insert wref rect (nativeFloats s)
                            , movingNatives = Set.delete wref (movingNatives s) }
                        whenJust crossed $ \dropTag ->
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
                modify $ \s -> s
                    { nativeFloats = Map.adjust (const rect) wr (nativeFloats s)
                    , movingNatives = Set.delete wr (movingNatives s) }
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
                             , movingNatives = Set.empty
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
