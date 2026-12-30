{-# LANGUAGE OverloadedStrings #-}
module Properties where

import Test.QuickCheck
import qualified XMonad.StackSet as W
import MCMonad.Core
    ( WindowRef(..), ScreenId(..), ScreenDetail(..), Rectangle(..)
    , updateAffinities, visibleAffinities, resolveFocusedWindow
    , FocusIntent(..), armingIntent, isFocusIntentTarget
    , isIntentTargetPid, isSettlingEcho, isSettlingPidEcho
    , withinSettleWindow
    , armKillChurnSuppression, armEmptyWorkspaceGuard, shouldSuppressFrontApp
    , PendingWindow(..), ParkRetries(..), Timer(..), Layout(..), LayoutClass(..)
    )
import MCMonad.IPC (WindowInfo(..), Command(..), Event(..), eventLogSummary, decodeEvent, OverlayScreenEntry(..), OverlayIgnoredWindow(..), parseIgnoredFact)
import MCMonad.Main (onHiddenWorkspace, pairBurst, confirmedFocusTarget)
import MCMonad.Affinity
import qualified Data.Aeson as Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.Text as Text
import MCMonad.Persistence
    ( SerialState(..), SerStack(..), persistenceVersion, serialToWindowSet
    , windowSetToSerial
    , partitionPending, placePending, mergePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras
    , SavedLayouts(..), snapshotLayouts, restoreLayouts
    )
import MCMonad.Operations
    ( frameIsParked, parkRetry, maxParkRetries, reassignScreens
    , chooseOriginTag, unmanagedOriginTTL
    , freshReclaim, pruneReclaims, reclaimOriginTTL, reclaimOriginCap
    , placeManaged, windowsToPark, raiseOrder, stillNative
    , screenAt, rectOverlapArea, crossedScreenTag, nativeFrameOn
    , RepairStep(..), repairStep, maxRepairAttempts
    , attributeIgnoredWindows
    , replaceWindowIdentity
    )
import MCMonad.Sway (viewOnScreen)
import MCMonad.Layout (Full(..), Tall(..), Mirror(..), Choose(..), CL(..))
import qualified Data.List as L
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Maybe (isNothing, fromMaybe)
import Data.Time.Clock (UTCTime, addUTCTime, diffUTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Data.Int (Int32)
import Data.Word (Word32)
import Control.Monad (foldM)
import Text.Read (readMaybe)

-- Simplified layout for testing (no need for real LayoutClass)
type TestLayout = Int  -- just a placeholder
type TestStackSet = W.StackSet String TestLayout WindowRef ScreenId ScreenDetail

-- Arbitrary instances
instance Arbitrary WindowRef where
    arbitrary = WindowRef <$> arbitrary <*> arbitrary

instance Arbitrary ScreenId where
    arbitrary = S <$> choose (0, 3)

instance Arbitrary ScreenDetail where
    arbitrary = SD <$> (Rectangle <$> arbitrary <*> arbitrary <*> (abs <$> arbitrary) <*> (abs <$> arbitrary))

instance Arbitrary TestStackSet where
    arbitrary = do
        numWS <- choose (1, 20)
        numSc <- choose (1, min numWS 4)
        numWin <- choose (0, 40)
        let tags = map show [1..numWS]
            layout = 0 :: TestLayout
        -- Generate unique windows
        wins <- vectorOf numWin (WindowRef <$> choose (1, 10000) <*> choose (1, 1000))
        let uniqueWins = L.nubBy (\a b -> wrWindowId a == wrWindowId b) wins
        scDetails <- vectorOf numSc arbitrary
        let ss0 = W.new layout tags scDetails
        -- Insert windows into random workspaces
        foldM (\ss w -> do
            tag <- elements tags
            return $ W.insertUp w (W.view tag ss)
            ) ss0 uniqueWins

-- INVARIANT: helper
invariant :: TestStackSet -> Bool
invariant ss =
    -- W.allWindows already removes duplicates. Inspect every raw zipper,
    -- including both sides of its focus and all hidden workspaces.
    let ids = [ wrWindowId w | wsp <- W.workspaces ss, w <- W.integrate' (W.stack wsp) ]
    in length ids == Set.size (Set.fromList ids)

-- A WindowServer number is unique even across PID changes. Generate only
-- plausible fresh insertions here. The kernel checks collisions separately.
freshWindow :: WindowRef -> TestStackSet -> Bool
freshWindow w x = wrWindowId w `notElem` map wrWindowId (W.allWindows x)

-- === STRUCTURAL INVARIANTS ===

prop_invariant :: TestStackSet -> Bool
prop_invariant = invariant

-- === FOCUS OPERATIONS ===

prop_focusUp_focusDown :: TestStackSet -> Bool
prop_focusUp_focusDown x = W.focusUp (W.focusDown x) == x

prop_focusDown_focusUp :: TestStackSet -> Bool
prop_focusDown_focusUp x = W.focusDown (W.focusUp x) == x

prop_focusMaster_idem :: TestStackSet -> Bool
prop_focusMaster_idem x = W.focusMaster (W.focusMaster x) == x

prop_focusUp_invariant :: TestStackSet -> Bool
prop_focusUp_invariant x = invariant (W.focusUp x)

prop_focusDown_invariant :: TestStackSet -> Bool
prop_focusDown_invariant x = invariant (W.focusDown x)

prop_focusMaster_invariant :: TestStackSet -> Bool
prop_focusMaster_invariant x = invariant (W.focusMaster x)

prop_focusUp_local :: TestStackSet -> Bool
prop_focusUp_local x = W.hidden (W.focusUp x) == W.hidden x

prop_focusDown_local :: TestStackSet -> Bool
prop_focusDown_local x = W.hidden (W.focusDown x) == W.hidden x

prop_focus_all_l :: TestStackSet -> Bool
prop_focus_all_l x =
    let n = length (W.index x)
    in foldr (const W.focusUp) x [1..n] == x

prop_focus_all_r :: TestStackSet -> Bool
prop_focus_all_r x =
    let n = length (W.index x)
    in foldr (const W.focusDown) x [1..n] == x

-- focusWindow
prop_focusWindow_works :: TestStackSet -> Bool
prop_focusWindow_works x = case W.peek x of
    Nothing -> True
    Just w -> W.peek (W.focusWindow w x) == Just w

prop_focusWindow_invariant :: TestStackSet -> Property
prop_focusWindow_invariant x = case W.peek x of
    Nothing -> property True
    Just w -> property $ invariant (W.focusWindow w x)

-- === VIEW OPERATIONS ===

prop_view_current :: TestStackSet -> Property
prop_view_current x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    W.currentTag (W.view t x) == t

prop_view_idem :: TestStackSet -> Property
prop_view_idem x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    W.view t (W.view t x) == W.view t x

prop_view_reversible :: TestStackSet -> Property
prop_view_reversible x =
    let t = W.currentTag x
    in forAll (elements (map W.tag $ W.workspaces x)) $ \t' ->
        W.view t (W.view t' x) == x || W.currentTag (W.view t (W.view t' x)) == t

prop_view_invariant :: TestStackSet -> Property
prop_view_invariant x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    invariant (W.view t x)

-- greedyView
prop_greedyView_current :: TestStackSet -> Property
prop_greedyView_current x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    W.currentTag (W.greedyView t x) == t

prop_greedyView_invariant :: TestStackSet -> Property
prop_greedyView_invariant x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    invariant (W.greedyView t x)

-- === INSERT / DELETE ===

prop_insertUp_invariant :: WindowRef -> TestStackSet -> Property
prop_insertUp_invariant w x = freshWindow w x ==> invariant (W.insertUp w x)

prop_insert_delete :: WindowRef -> TestStackSet -> Property
prop_insert_delete w x = not (W.member w x) ==> W.delete w (W.insertUp w x) == x

prop_delete_invariant :: TestStackSet -> Property
prop_delete_invariant x = case W.peek x of
    Nothing -> property True
    Just w -> property $ invariant (W.delete w x)

prop_delete_member :: TestStackSet -> Property
prop_delete_member x = case W.peek x of
    Nothing -> property True
    Just w -> property $ not (W.member w (W.delete w x))

prop_insert_member :: WindowRef -> TestStackSet -> Property
prop_insert_member w x = not (W.member w x) ==> W.member w (W.insertUp w x)

prop_size_insert :: WindowRef -> TestStackSet -> Property
prop_size_insert w x = not (W.member w x) ==>
    length (W.allWindows (W.insertUp w x)) == length (W.allWindows x) + 1

prop_insert_local :: WindowRef -> TestStackSet -> Property
prop_insert_local w x = not (W.member w x) ==>
    W.hidden (W.insertUp w x) == W.hidden x

-- === SWAP OPERATIONS ===

prop_swapMaster_invariant :: TestStackSet -> Bool
prop_swapMaster_invariant x = invariant (W.swapMaster x)

prop_swapUp_invariant :: TestStackSet -> Bool
prop_swapUp_invariant x = invariant (W.swapUp x)

prop_swapDown_invariant :: TestStackSet -> Bool
prop_swapDown_invariant x = invariant (W.swapDown x)

prop_swapMaster_focus :: TestStackSet -> Bool
prop_swapMaster_focus x = W.peek (W.swapMaster x) == W.peek x

prop_swapUp_focus :: TestStackSet -> Bool
prop_swapUp_focus x = W.peek (W.swapUp x) == W.peek x

prop_swapDown_focus :: TestStackSet -> Bool
prop_swapDown_focus x = W.peek (W.swapDown x) == W.peek x

prop_swapMaster_idem :: TestStackSet -> Bool
prop_swapMaster_idem x = W.swapMaster (W.swapMaster x) == W.swapMaster x

prop_swapMaster_local :: TestStackSet -> Bool
prop_swapMaster_local x = W.hidden (W.swapMaster x) == W.hidden x

-- === SHIFT ===

prop_shift_invariant :: TestStackSet -> Property
prop_shift_invariant x = forAll (elements (map W.tag $ W.workspaces x)) $ \t ->
    invariant (W.shift t x)

prop_shift_reversible :: TestStackSet -> Property
prop_shift_reversible x = case W.peek x of
    Nothing -> property True
    Just _ ->
        let t = W.currentTag x
            otherTags = filter (/= t) (map W.tag $ W.workspaces x)
        in  case otherTags of
            [] -> property True  -- only one workspace, nothing to shift to
            _  -> forAll (elements otherTags) $ \t' ->
                let shifted = W.shift t' x
                in case W.peek shifted of
                    Nothing -> property True  -- focus moved, can't trivially reverse
                    Just _ -> property $ invariant shifted

-- === FLOAT ===

prop_float_invariant :: TestStackSet -> Property
prop_float_invariant x = case W.peek x of
    Nothing -> property True
    Just w -> property $ invariant (W.float w (W.RationalRect 0 0 0.5 0.5) x)

prop_float_sink :: TestStackSet -> Property
prop_float_sink x = case W.peek x of
    Nothing -> property True
    Just w -> property $ W.sink w (W.float w (W.RationalRect 0 0 1 1) x) == x

-- === QUERY ===

prop_member_peek :: TestStackSet -> Bool
prop_member_peek x = case W.peek x of
    Nothing -> True
    Just w -> W.member w x

prop_allWindows_member :: TestStackSet -> Bool
prop_allWindows_member x = all (`W.member` x) (W.allWindows x)

prop_currentTag :: TestStackSet -> Bool
prop_currentTag x = W.currentTag x == W.tag (W.workspace (W.current x))

-- === SCREENS ===

prop_screens_current :: TestStackSet -> Bool
prop_screens_current x = W.current x `elem` W.screens x

-- === WORKSPACE MAPPING ===

prop_mapLayout_id :: TestStackSet -> Bool
prop_mapLayout_id x = W.mapLayout id x == x

-- === AFFINITY ===

prop_updateAffinities_records_visible :: TestStackSet -> Bool
prop_updateAffinities_records_visible ss =
    let aff = updateAffinities ss Map.empty
        visibleTags = map (W.tag . W.workspace) (W.current ss : W.visible ss)
    in all (`Map.member` aff) visibleTags

prop_updateAffinities_preserves_hidden :: TestStackSet -> Bool
prop_updateAffinities_preserves_hidden ss =
    let hiddenTags = map W.tag (W.hidden ss)
        -- Seed: pretend all hidden workspaces were on screen S 99
        seed = Map.fromList [(t, S 99) | t <- hiddenTags]
        aff = updateAffinities ss seed
    in all (\t -> Map.lookup t aff == Just (S 99)) hiddenTags

prop_viewOnScreen_invariant :: TestStackSet -> Property
prop_viewOnScreen_invariant ss =
    let screens = W.current ss : W.visible ss
        sids = map W.screen screens
    in length sids >= 2 ==>
        forAll (elements sids) $ \sid ->
            forAll (elements (map W.tag (W.hidden ss) ++ map (W.tag . W.workspace) screens)) $ \tag ->
                invariant (viewOnScreen sid tag ss)

prop_viewOnScreen_places_workspace :: TestStackSet -> Property
prop_viewOnScreen_places_workspace ss =
    let screens = W.current ss : W.visible ss
        sids = map W.screen screens
        hiddenTags = map W.tag (W.hidden ss)
    in (length sids >= 2 && not (null hiddenTags)) ==>
        forAll (elements sids) $ \sid ->
            forAll (elements hiddenTags) $ \tag ->
                let ss' = viewOnScreen sid tag ss
                in W.currentTag ss' == tag

-- === FOCUS RESOLUTION ===
--
-- These properties guard the multi-window-per-app focus fix. The historic
-- bug was that on every FrontAppChanged event, focus would jump to
-- @find ((== pid) . wrPid) (W.allWindows ws)@ — i.e. the first window
-- with that PID — which made multi-window apps (browsers, etc.)
-- indistinguishable when the user clicked any of their windows.

-- | A StackSet containing two distinct windows that share a PID, with a
-- handle to both. Used to demonstrate the bug and verify the fix.
data SharedPidWindows = SharedPidWindows
    { spsStackSet :: TestStackSet
    , spsW1       :: WindowRef
    , spsW2       :: WindowRef
    }
    deriving Show

instance Arbitrary SharedPidWindows where
    arbitrary = do
        baseSS <- arbitrary
        let usedWids = map wrWindowId (W.allWindows baseSS)
        pid <- choose (1, 1000)
        -- Use a wid range disjoint from baseSS's generator to avoid the
        -- "insertUp of a duplicate is a no-op" trap in W.StackSet.
        wid1 <- choose (20001, 30000) `suchThat` (`notElem` usedWids)
        wid2 <- choose (20001, 30000) `suchThat`
                  (\w -> w /= wid1 && w `notElem` usedWids)
        let w1 = WindowRef wid1 pid
            w2 = WindowRef wid2 pid
            tag = W.currentTag baseSS
            withW1 = W.insertUp w1 (W.view tag baseSS)
            withBoth = W.insertUp w2 withW1
        return (SharedPidWindows withBoth w1 w2)

-- | The historic (broken) PID-only focus logic. Kept here only so the
-- bug-reproduction property has something to test against.
brokenPidOnlyFocus :: Int32 -> TestStackSet -> Maybe TestStackSet
brokenPidOnlyFocus pid ws =
    case L.find ((== pid) . wrPid) (W.allWindows ws) of
        Just wr | W.peek ws /= Just wr -> Just (W.focusWindow wr ws)
        _                              -> Nothing

-- | Windows on the current workspace, used to generate exact-window
-- focus cases without depending on StackSet's internal ordering.
currentWorkspaceWindowsForTest :: TestStackSet -> [WindowRef]
currentWorkspaceWindowsForTest ss =
    W.integrate' (W.stack (W.workspace (W.current ss)))

-- Windows parked on a hidden workspace. Permanently out of reach: no
-- macOS focus signal may change *what is displayed*.
hiddenWindowsForTest :: TestStackSet -> [WindowRef]
hiddenWindowsForTest ss =
    concatMap (W.integrate' . W.stack) (W.hidden ss)

-- For any window on the *current* workspace, asking resolveFocusedWindow
-- for it results in that exact window being focused — regardless of
-- whether other windows share its PID. This is the within-workspace
-- multi-window-per-app precision the AX path exists for.
prop_focusedWindow_picks_exact :: TestStackSet -> Property
prop_focusedWindow_picks_exact ss = case currentWorkspaceWindowsForTest ss of
    [] -> property True
    wins -> forAll (elements wins) $ \wr ->
        let r = resolveFocusedWindow (wrWindowId wr) (wrPid wr) ss
            focused = maybe (W.peek ss) W.peek r
        in focused === Just wr

-- A focused-window event targeting a window outside the current
-- workspace must be a no-op. This is the property that prevents
-- macOS-originated focus signals — Chrome rendering a hidden tab,
-- the AX side-effect cascade from mcmonad's own 'FocusWindow'
-- commands, an app activating on the other monitor — from dragging
-- the current screen anywhere the user didn't ask.
prop_focusedWindow_off_workspace_is_no_op :: TestStackSet -> Property
prop_focusedWindow_off_workspace_is_no_op ss =
    case hiddenWindowsForTest ss of
        [] -> property True
        wins -> forAll (elements wins) $ \wr ->
            property $ isNothing
                     $ resolveFocusedWindow (wrWindowId wr) (wrPid wr) ss

-- resolveFocusedWindow never *displays* a workspace that wasn't already
-- displayed. It may move the current screen to a secondary monitor
-- (that's "active workspace follows focus"), so the current tag can
-- change — but only to a tag that was already on a monitor, and the set
-- of displayed tags is untouched.
prop_focusedWindow_never_changes_displayed_set :: TestStackSet -> Property
prop_focusedWindow_never_changes_displayed_set ss = case W.allWindows ss of
    [] -> property True
    wins -> forAll (elements wins) $ \wr ->
        case resolveFocusedWindow (wrWindowId wr) (wrPid wr) ss of
            Nothing  -> property True
            Just ss' -> displayedTags ss' === displayedTags ss
  where
    displayedTags s =
        L.sort (map (W.tag . W.workspace) (W.current s : W.visible s))

-- The point of the widening: a window on a secondary monitor can be
-- focused, and doing so makes that monitor current. Clicking a window
-- on the other screen moves mcmonad's notion of "here".
prop_focusedWindow_follows_to_other_screen :: TestStackSet -> Property
prop_focusedWindow_follows_to_other_screen ss =
    let secondary = concatMap (W.integrate' . W.stack . W.workspace)
                              (W.visible ss)
    in case secondary of
        [] -> property True
        wins -> forAll (elements wins) $ \wr ->
            case resolveFocusedWindow (wrWindowId wr) (wrPid wr) ss of
                Nothing  -> property False  -- displayed window must resolve
                Just ss' -> conjoin
                    [ W.peek ss' === Just wr
                    , W.findTag wr ss' === Just (W.currentTag ss')
                    ]

-- resolveFocusedWindow preserves the no-duplicates invariant.
prop_focusedWindow_invariant :: TestStackSet -> Property
prop_focusedWindow_invariant ss = case currentWorkspaceWindowsForTest ss of
    [] -> property True
    wins -> forAll (elements wins) $ \wr ->
        property $ maybe True invariant
                 $ resolveFocusedWindow (wrWindowId wr) (wrPid wr) ss

-- An unknown (wid, pid) is a no-op. Wid is outside both the base
-- generator range (1..10000) and the SharedPidWindows range (20001..30000).
prop_focusedWindow_unknown_noop :: TestStackSet -> Bool
prop_focusedWindow_unknown_noop ss =
    isNothing (resolveFocusedWindow 4294967290 (-12345) ss)

-- THE BUG REPRO. With two windows sharing a PID, resolveFocusedWindow
-- distinguishes between them: asking for w1 focuses w1, asking for w2
-- focuses w2.
prop_focusedWindow_distinguishes_shared_pid :: SharedPidWindows -> Property
prop_focusedWindow_distinguishes_shared_pid (SharedPidWindows ss w1 w2) =
    let r1 = resolveFocusedWindow (wrWindowId w1) (wrPid w1) ss
        r2 = resolveFocusedWindow (wrWindowId w2) (wrPid w2) ss
        focused1 = maybe (W.peek ss) W.peek r1
        focused2 = maybe (W.peek ss) W.peek r2
    in (focused1 === Just w1) .&&. (focused2 === Just w2)

-- The companion "broken logic is broken" property: with two windows
-- sharing a PID, the historic PID-only lookup is INDISTINGUISHABLE
-- between them — it always lands on the same window regardless of
-- which the caller meant. This is the failure mode the fix removes.
prop_brokenPidOnly_indistinguishable :: SharedPidWindows -> Property
prop_brokenPidOnly_indistinguishable (SharedPidWindows ss w1 w2) =
    let r1 = brokenPidOnlyFocus (wrPid w1) ss
        r2 = brokenPidOnlyFocus (wrPid w2) ss
        focused1 = maybe (W.peek ss) W.peek r1
        focused2 = maybe (W.peek ss) W.peek r2
    in focused1 === focused2

-- The FrontAppChanged handler refines its PID to one exact AX-focused
-- identity before acting. The decision must preserve that identity rather
-- than return whichever same-PID window happens to occur first.
prop_confirmedFocusTarget_preserves_exact :: SharedPidWindows -> Property
prop_confirmedFocusTarget_preserves_exact (SharedPidWindows ss w1 w2) =
    conjoin
        [ confirmedFocusTarget w1 ss === Just w1
        , confirmedFocusTarget w2 ss === Just w2
        , confirmedFocusTarget (WindowRef 4294967290 (-12345)) ss === Nothing
        ]

-- === FOCUS AUTHORITY (FocusIntent / armingIntent / isFocusIntentTarget) ===
--
-- 'MCMonad.Operations.windows' arms a 'FocusIntent' on every focus
-- change. The event-handler path in 'MCMonad.Main' classifies arriving
-- AX/NSWorkspace events against the intent into three buckets:
--
--   * exact target match — AX confirmation, no-op.
--   * same app, different window — intra-app focus change (typically a
--     user clicking another window in the same app); accept and clear.
--   * a window this pass just laid out, inside the settle window — our
--     own echo, no-op.
--   * any other window on a screen — follow it and clear the intent.
--
-- These properties cover the pure helpers that drive the dispatch.

-- | A pair of distinct WindowRefs that live in *different* apps.
data CrossAppPair = CrossAppPair WindowRef WindowRef deriving Show

instance Arbitrary CrossAppPair where
    arbitrary = do
        wid1 <- choose (1, 10000)
        wid2 <- choose (1, 10000) `suchThat` (/= wid1)
        pid1 <- choose (1, 1000)
        pid2 <- choose (1, 1000) `suchThat` (/= pid1)
        return (CrossAppPair (WindowRef wid1 pid1) (WindowRef wid2 pid2))

-- | A pair of distinct WindowRefs that live in the *same* app.
data SameAppPair = SameAppPair WindowRef WindowRef deriving Show

instance Arbitrary SameAppPair where
    arbitrary = do
        wid1 <- choose (1, 10000)
        wid2 <- choose (1, 10000) `suchThat` (/= wid1)
        pid  <- choose (1, 1000)
        return (SameAppPair (WindowRef wid1 pid) (WindowRef wid2 pid))

-- armingIntent arms whenever there is a target focus to record. This
-- happens after every focus-bearing 'windows' transition, not just
-- cross-app changes: intra-app bounces are possible too.
prop_armingIntent_arms_when_target :: WindowRef -> Bool
prop_armingIntent_arms_when_target w =
    case armingIntent originBase Set.empty (Just w) of
        Just i  -> fiTarget i == Just w
        Nothing -> False

-- Viewing an EMPTY workspace must still arm — target-less. The old
-- behavior (clearing the intent) is pinned OUT: it left zero
-- suppression at the exact moment macOS focus necessarily remained on
-- another screen's window, so that window's first ambient echo yanked
-- the current screen back across monitors, and the user's next
-- workspace view executed on the stolen screen (the "jumped to empty
-- workspace, pressed a view key, it all happened on the wrong screen"
-- bug of 2026-07-24).
prop_armingIntent_nothing_arms_targetless :: [WindowRef] -> Bool
prop_armingIntent_nothing_arms_targetless ws =
    case armingIntent originBase (Set.fromList ws) Nothing of
        Nothing -> False
        Just i  -> fiTarget i == Nothing
                   && all (\w -> isSettlingEcho (wrWindowId w) (wrPid w) i) ws
                   && withinSettleWindow originBase i

-- A target-less intent never reads as a confirmation of anything: both
-- confirmation predicates must reject every window/pid, so the handler
-- can only settle-suppress or follow — never push back.
prop_targetless_never_confirms :: WindowRef -> Bool
prop_targetless_never_confirms w =
    case armingIntent originBase (Set.singleton w) Nothing of
        Nothing -> False
        Just i  -> not (isFocusIntentTarget (wrWindowId w) (wrPid w) i)
                   && not (isIntentTargetPid (wrPid w) i)

-- isFocusIntentTarget identifies the exact (wid, pid) of the intent's
-- target — the AX confirmation signal — and only that pair.
prop_isFocusIntentTarget_recognises_target :: WindowRef -> Bool
prop_isFocusIntentTarget_recognises_target w =
    case armingIntent originBase Set.empty (Just w) of
        Nothing -> False
        Just i  -> isFocusIntentTarget (wrWindowId w) (wrPid w) i

-- A different window (anywhere — different wid, different pid, or both)
-- is NOT the target.
prop_isFocusIntentTarget_distinguishes :: WindowRef -> WindowRef -> Property
prop_isFocusIntentTarget_distinguishes w1 w2 =
    (wrWindowId w1, wrPid w1) /= (wrWindowId w2, wrPid w2)
    ==> case armingIntent originBase Set.empty (Just w1) of
            Nothing -> property False
            Just i  -> property $ not (isFocusIntentTarget (wrWindowId w2) (wrPid w2) i)

-- isIntentTargetPid is the looser predicate the handlers use for both
-- (a) NSWorkspace confirmation echoes — same-pid means the right app is
-- front — and (b) intra-app AX divergence — same-pid different-wid
-- means a different window of the target's app gained focus.
prop_isIntentTargetPid_matches_same_pid :: SameAppPair -> Bool
prop_isIntentTargetPid_matches_same_pid (SameAppPair from to) =
    case armingIntent originBase Set.empty (Just to) of
        Nothing -> False
        Just i  -> isIntentTargetPid (wrPid from) i
                   && isIntentTargetPid (wrPid to) i

-- And it does NOT match a different pid (cross-app divergence).
prop_isIntentTargetPid_distinguishes_other_pid :: CrossAppPair -> Bool
prop_isIntentTargetPid_distinguishes_other_pid (CrossAppPair from to) =
    case armingIntent originBase Set.empty (Just to) of
        Nothing -> False
        Just i  -> isIntentTargetPid (wrPid to) i
                   && not (isIntentTargetPid (wrPid from) i)

-- === SETTLING-ECHO SUPPRESSION (fiSettling) ===
--
-- 'MCMonad.Operations.windows' writes frames to every window on every
-- screen, then arms the intent with that whole set as 'fiSettling'. The
-- AX/NSWorkspace echoes those writes provoke — especially for windows on
-- the *other* monitor — must be recognised as our own settling, not as
-- the user looking elsewhere. Getting this wrong is the "Opt-h/l/j makes
-- focus jump to the wrong screen" bug: an echo is read as the user
-- looking elsewhere and flips the current screen.

-- A window that was part of the just-laid-out set is a settling echo,
-- whatever its pid — so the handler no-ops it instead of pushing back.
prop_isSettlingEcho_recognises_laid_out :: WindowRef -> [WindowRef] -> Property
prop_isSettlingEcho_recognises_laid_out w rest =
    case armingIntent originBase (Set.fromList (w : rest)) (Just w) of
        Nothing -> property False
        Just i  -> property $ isSettlingEcho (wrWindowId w) (wrPid w) i

-- Any member of the settling set is recognised, not only the focus
-- target — this is the whole point (secondary-monitor windows we moved
-- but did not focus).
prop_isSettlingEcho_covers_whole_set :: WindowRef -> WindowRef -> Property
prop_isSettlingEcho_covers_whole_set target other =
    (wrWindowId target, wrPid target) /= (wrWindowId other, wrPid other)
    ==> case armingIntent originBase (Set.fromList [target, other]) (Just target) of
            Nothing -> property False
            Just i  -> property $ isSettlingEcho (wrWindowId other) (wrPid other) i

-- A window we did NOT lay out is not a settling echo — otherwise a real
-- focus change would be swallowed forever.
prop_isSettlingEcho_rejects_outsider :: WindowRef -> WindowRef -> Property
prop_isSettlingEcho_rejects_outsider target outsider =
    outsider `notElem` [target]
    && (wrWindowId target, wrPid target) /= (wrWindowId outsider, wrPid outsider)
    ==> case armingIntent originBase (Set.singleton target) (Just target) of
            Nothing -> property False
            Just i  -> property $
                not (isSettlingEcho (wrWindowId outsider) (wrPid outsider) i)

-- The PID-only front-app variant matches when any settling window shares
-- the pid, and rejects a pid absent from the set.
prop_isSettlingPidEcho_matches_and_rejects :: WindowRef -> Int32 -> Property
prop_isSettlingPidEcho_matches_and_rejects w otherPid =
    otherPid /= wrPid w
    ==> case armingIntent originBase (Set.singleton w) (Just w) of
            Nothing -> property False
            Just i  -> property $
                isSettlingPidEcho (wrPid w) i
                && not (isSettlingPidEcho otherPid i)

-- The settle window is what makes echo-suppression safe: a set member is
-- suppressible at arming time, but NOT once the grace has elapsed — past
-- the deadline the same window's event is a genuine later user switch and
-- must be free to move the current screen. (settleGrace is 0.6s.)
prop_settle_window_bounds_suppression :: WindowRef -> Property
prop_settle_window_bounds_suppression w =
    case armingIntent originBase (Set.singleton w) (Just w) of
        Nothing -> property False
        Just i  -> property $
            withinSettleWindow originBase i
            && not (withinSettleWindow (addUTCTime 2 originBase) i)

-- settleGrace exists to cover the real macOS AX-settle burst (per
-- CommandExecutor.swift's own DEFIED re-verify, ~500ms), not just an
-- instant. An echo arriving comfortably inside that burst (0.4s in) must
-- still read as suppressible, or a multi-screen layout pass — whose
-- settling echoes take longer to all arrive — starts leaking late echoes
-- through as spurious "genuine" focus switches.
prop_settle_window_covers_real_burst :: WindowRef -> Property
prop_settle_window_covers_real_burst w =
    case armingIntent originBase (Set.singleton w) (Just w) of
        Nothing -> property False
        Just i  -> property $ withinSettleWindow (addUTCTime 0.4 originBase) i


-- === PERSISTENCE ROUND-TRIP (MCMonad.Persistence) ===
--
-- Identity is exact 'WindowRef' equality. The properties below
-- exercise the three classes of behaviour at restore time:
--
--   1. Saved windows that are in the live list stay where they
--      were (round-trip).
--   2. Saved windows NOT in the live list are dropped (stale).
--   3. Live windows NOT in the saved set are returned to the
--      caller for the manage hook (new).
--
-- The matcher / tier / fingerprint machinery that used to live in
-- this module is gone — see commit `<TBD>` for the rationale. The
-- properties below replace seven previous ones with three because
-- there's nothing else worth asserting.

-- | A tiny WindowInfo with bland defaults — only wid and pid matter
-- to the persistence layer.
mkWindowInfo :: Word32 -> Int32 -> WindowInfo
mkWindowInfo wid pid = WindowInfo
    { wiWindowId            = wid
    , wiPid                 = pid
    , wiTitle               = Nothing
    , wiAppName             = Nothing
    , wiBundleId            = Nothing
    , wiSubrole             = Nothing
    , wiIsDialog            = False
    , wiIsFixedSize         = False
    , wiHasCloseButton      = True
    , wiHasFullscreenButton = True
    , wiFrame               = Rectangle 0 0 100 100
    }

-- | A two-workspace, two-screen SerialState carrying explicit
-- WindowRefs, plus a live list of WindowInfos. Used for the three
-- persistence properties below.
--
-- Saved layout:
--   workspace "L" on screen 0, focus = wrL1, down = [wrL2]
--   workspace "R" on screen 1, focus = wrR1
--
-- Live windows are a (possibly partial, possibly extended) subset:
--   * 'kept'      — saved refs the user has had since save.
--   * 'newRefs'   — fresh refs that should fall through to manage hook.
genPersistCase :: Gen ([WindowRef], [WindowRef], [WindowRef])
genPersistCase = do
    let mkRef n = WindowRef n 100
    -- Three saved refs (wrL1 + wrL2 on "L", wrR1 on "R").
    let savedRefs = [mkRef 1, mkRef 2, mkRef 3]
    -- Decide which subset of saved survives ("still live").
    keep <- sublistOf savedRefs
    -- Extra live refs that aren't saved.
    extras <- listOf (do
        n <- choose (100 :: Word32, 200)
        return (WindowRef n 200))
    return (savedRefs, keep, extras)

buildSavedState :: [WindowRef] -> SerialState WindowRef
buildSavedState [wrL1, wrL2, wrR1] = SerialState
    { ssVersion    = persistenceVersion
    , ssStacks     = [ ("L", Just (SerStack wrL1 [] [wrL2]))
                     , ("R", Just (SerStack wrR1 [] []))
                     ]
    , ssCurrentTag = "L"
    , ssFloating   = []
    , ssAffinity   = [("L", 0), ("R", 1)]
    , ssTimers     = []
    , ssNextTimerId = 1
    }
buildSavedState _ = error "buildSavedState: expected 3 saved refs"

twoScreens :: [(ScreenId, ScreenDetail)]
twoScreens =
    [ (S 0, SD (Rectangle 0 0 1000 1000))
    , (S 1, SD (Rectangle 1000 0 1000 1000))
    ]

twoTags :: [String]
twoTags = ["L", "R"]

-- After restore, the WindowSet contains exactly the saved refs that
-- are still live. Refs in 'kept' must be present; saved refs NOT in
-- 'kept' (i.e. stale) must be absent.
prop_persistence_round_trip :: Property
prop_persistence_round_trip = forAll genPersistCase $ \(savedRefs, kept, extras) ->
    let saved = buildSavedState savedRefs
        lives = [ mkWindowInfo (wrWindowId r) (wrPid r) | r <- kept ++ extras ]
        ws0 :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws0 = serialToWindowSet (0 :: Int) twoTags twoScreens saved
        liveSet = Set.fromList [WindowRef (wiWindowId wi) (wiPid wi) | wi <- lives]
        stale = filter (`Set.notMember` liveSet) (W.allWindows ws0)
        ws = foldr W.delete ws0 stale
        present = W.allWindows ws
        staleRefs = filter (`notElem` kept) savedRefs
    in counterexample ("kept=" ++ show kept ++ " stale=" ++ show staleRefs
                        ++ " present=" ++ show present) $
       all (`elem` present)    kept
       .&&. all (`notElem` present) staleRefs

-- The unmatched list is exactly the live refs that don't appear in
-- the (reconciled) WindowSet — i.e. windows not covered by saved
-- state. These are the ones that go through the manage hook.
prop_persistence_unmatched_are_new :: Property
prop_persistence_unmatched_are_new = forAll genPersistCase $ \(savedRefs, kept, extras) ->
    let saved = buildSavedState savedRefs
        lives = [ mkWindowInfo (wrWindowId r) (wrPid r) | r <- kept ++ extras ]
        ws0 :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws0 = serialToWindowSet (0 :: Int) twoTags twoScreens saved
        liveSet = Set.fromList [WindowRef (wiWindowId wi) (wiPid wi) | wi <- lives]
        stale = filter (`Set.notMember` liveSet) (W.allWindows ws0)
        ws = foldr W.delete ws0 stale
        inWs wi = let wr = WindowRef (wiWindowId wi) (wiPid wi) in W.member wr ws
        unmatched = filter (not . inWs) lives
        expectedNew = [ WindowRef (wiWindowId wi) (wiPid wi) | wi <- unmatched ]
    in counterexample ("extras=" ++ show extras ++ " unmatched=" ++ show expectedNew) $
       map (\wr -> (wrWindowId wr, wrPid wr)) expectedNew
       === map (\wr -> (wrWindowId wr, wrPid wr)) extras

-- Round-trip preservation: saved windows that survive land on the
-- workspace they were saved to (not somewhere else).
prop_persistence_workspace_preserved :: Property
prop_persistence_workspace_preserved = forAll genPersistCase $ \(savedRefs, kept, _extras) ->
    let saved = buildSavedState savedRefs
        ws0 :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws0 = serialToWindowSet (0 :: Int) twoTags twoScreens saved
        liveSet = Set.fromList kept
        stale = filter (`Set.notMember` liveSet) (W.allWindows ws0)
        ws = foldr W.delete ws0 stale
        -- Expected: "L" holds wrL1 and/or wrL2; "R" holds wrR1.
        [wrL1, wrL2, wrR1] = savedRefs
        windowsOn tag = case lookup tag [(W.tag w, W.integrate' (W.stack w))
                                          | w <- W.workspaces ws] of
            Just xs -> xs
            Nothing -> []
        lWins = windowsOn "L"
        rWins = windowsOn "R"
    in conjoin
        [ counterexample ("wrL1 on L? kept=" ++ show kept)
            ((wrL1 `elem` kept) === (wrL1 `elem` lWins))
        , counterexample ("wrL2 on L? kept=" ++ show kept)
            ((wrL2 `elem` kept) === (wrL2 `elem` lWins))
        , counterexample ("wrR1 on R? kept=" ++ show kept)
            ((wrR1 `elem` kept) === (wrR1 `elem` rWins))
        ]

-- === FLOATING-MAP HYGIENE (the mcmonad.state leak) ===
--
-- 'W.float' inserts into the floating map unconditionally and
-- 'W.delete'' deliberately skips it (xmonad keeps the entry for
-- temporary removals), so float-only entries for dead windows used to
-- accumulate in mcmonad.state forever (~480 observed on 2026-07-17).
-- Three guards now enforce the invariant floating ⊆ allWindows:
-- restore prunes, save filters, and the unmanage / stale-window paths
-- use the full 'W.delete'.

-- Restoring a snapshot whose ssFloating carries entries for windows
-- absent from every stack drops exactly those entries.
prop_floating_pruned_on_restore :: Property
prop_floating_pruned_on_restore = forAll genPersistCase $ \(savedRefs, _, _) ->
    let wrL1 = head savedRefs
        garbage = WindowRef 9999 9999
        saved = (buildSavedState savedRefs)
            { ssFloating = [ (wrL1,    (0.1, 0.1, 0.5, 0.5))
                           , (garbage, (0.2, 0.2, 0.5, 0.5))
                           ]
            }
        ws :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws = serialToWindowSet (0 :: Int) twoTags twoScreens saved
    in counterexample ("floating=" ++ show (Map.keys (W.floating ws))) $
       Map.member wrL1 (W.floating ws)
       .&&. not (Map.member garbage (W.floating ws))

-- Saving keeps floating entries for members and never emits one for a
-- float-only (leaked) window.
prop_floating_pruned_on_save :: Property
prop_floating_pruned_on_save = forAll genPersistCase $ \(savedRefs, _, _) ->
    let wrL1 = head savedRefs
        garbage = WindowRef 9999 9999
        ws0 :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws0 = serialToWindowSet (0 :: Int) twoTags twoScreens
                                (buildSavedState savedRefs)
        ws  = ws0 { W.floating = Map.fromList
                        [ (wrL1,    W.RationalRect 0.1 0.1 0.5 0.5)
                        , (garbage, W.RationalRect 0.2 0.2 0.5 0.5)
                        ]
                  }
        ser = windowSetToSerial ws Map.empty [] 1
        savedFloats = map fst (ssFloating ser)
    in counterexample ("ssFloating=" ++ show savedFloats) $
       (wrL1 `elem` savedFloats) .&&. (garbage `notElem` savedFloats)

-- The stale-window reconciliation at restore uses the full 'W.delete':
-- a floated stale window loses its floating entry along with its stack
-- slot.
prop_stale_delete_clears_floating :: Property
prop_stale_delete_clears_floating = forAll genPersistCase $ \(savedRefs, _, _) ->
    let wrL1 = head savedRefs
        saved = (buildSavedState savedRefs)
            { ssFloating = [ (wrL1, (0.1, 0.1, 0.5, 0.5)) ] }
        ws0 :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws0 = serialToWindowSet (0 :: Int) twoTags twoScreens saved
        -- wrL1 died while mcmonad was down: reconcile exactly as
        -- 'restoreSnapshot' does.
        ws = foldr W.delete ws0 [wrL1]
    in counterexample ("floating=" ++ show (Map.keys (W.floating ws))) $
       not (W.member wrL1 ws)
       .&&. not (Map.member wrL1 (W.floating ws))

-- === serialToWindowSet RESPECTS ssAffinity ===
--
-- The regression sentinel for the Mod-w/Mod-e wrong-screen bug. The
-- pre-fix rebuilder put 'ssCurrentTag' on screen 0 and the remaining
-- workspaces on screens 1+ in config order, ignoring 'ssAffinity'.
-- On a two-monitor setup this swapped which workspace each monitor
-- held whenever 'ssCurrentTag' had been on screen 1 at save time.

-- Two screens, two workspaces with explicit affinity to opposite
-- screens — the rebuilder must place each on its saved screen,
-- regardless of which one is the saved current.
prop_serialToWindowSet_respects_affinity_two_screens :: Bool -> Property
prop_serialToWindowSet_respects_affinity_two_screens currentIsLeft =
    let tagL = "L"
        tagR = "R"
        allTags = [tagL, tagR]
        screens = [ (S 0, SD (Rectangle 0 0 1000 1000))
                  , (S 1, SD (Rectangle 1000 0 1000 1000))
                  ]
        saved = SerialState
            { ssVersion    = persistenceVersion
            , ssStacks     = [(tagL, Nothing), (tagR, Nothing)]
            , ssCurrentTag = if currentIsLeft then tagL else tagR
            , ssFloating   = []
            , ssAffinity   = [(tagL, 0), (tagR, 1)]
            , ssTimers     = []
            , ssNextTimerId = 1
            }
        ws :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws = serialToWindowSet (0 :: Int) allTags screens saved
        tagOn n = listToMaybe
                $ [ W.tag (W.workspace s)
                  | s <- W.current ws : W.visible ws
                  , W.screen s == S n
                  ]
    in counterexample (show ws) $
       (tagOn 0 === Just tagL) .&&. (tagOn 1 === Just tagR)
  where
    listToMaybe [] = Nothing
    listToMaybe (x:_) = Just x

-- Whichever workspace was saved as current must be the current one
-- after restore (the screen it lands on is whichever one its
-- ssAffinity says).
prop_serialToWindowSet_preserves_current_tag :: Bool -> Property
prop_serialToWindowSet_preserves_current_tag currentIsLeft =
    let tagL = "L"
        tagR = "R"
        allTags = [tagL, tagR]
        screens = [ (S 0, SD (Rectangle 0 0 1000 1000))
                  , (S 1, SD (Rectangle 1000 0 1000 1000))
                  ]
        cur = if currentIsLeft then tagL else tagR
        saved = SerialState
            { ssVersion    = persistenceVersion
            , ssStacks     = [(tagL, Nothing), (tagR, Nothing)]
            , ssCurrentTag = cur
            , ssFloating   = []
            , ssAffinity   = [(tagL, 0), (tagR, 1)]
            , ssTimers     = []
            , ssNextTimerId = 1
            }
        ws :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws = serialToWindowSet (0 :: Int) allTags screens saved
    in W.currentTag ws === cur

-- When 'ssAffinity' is empty (e.g. a save from an older format or a
-- single-screen session), the rebuilder must still produce something
-- sensible: the saved current tag goes on the first screen, the rest
-- in config order.
prop_serialToWindowSet_no_affinity_falls_back :: Property
prop_serialToWindowSet_no_affinity_falls_back =
    let allTags = ["a", "b", "c"]
        screens = [(S 0, SD (Rectangle 0 0 1000 1000))]
        saved = SerialState
            { ssVersion    = persistenceVersion
            , ssStacks     = []
            , ssCurrentTag = "b"
            , ssFloating   = []
            , ssAffinity   = []        -- no affinity hints
            , ssTimers     = []
            , ssNextTimerId = 1
            }
        ws :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws = serialToWindowSet (0 :: Int) allTags screens saved
    in W.currentTag ws === "b"

-- An affinity for an unplugged display must not claim a workspace. It still
-- belongs in the hidden pool and must survive the next state save.
prop_serialToWindowSet_keeps_workspace_from_absent_screen :: Property
prop_serialToWindowSet_keeps_workspace_from_absent_screen =
    let allTags = ["1", "5", "z"]
        screens = [(S 0, SD (Rectangle 0 0 1000 1000))]
        saved = SerialState
            { ssVersion    = persistenceVersion
            , ssStacks     = [("1", Nothing), ("5", Nothing), ("z", Nothing)]
            , ssCurrentTag = "z"
            , ssFloating   = []
            , ssAffinity   = [("1", 0), ("5", 1), ("z", 0)]
            , ssTimers     = []
            , ssNextTimerId = 1
            }
        ws :: W.StackSet String Int WindowRef ScreenId ScreenDetail
        ws = serialToWindowSet (0 :: Int) allTags screens saved
        restoredTags = L.sort (map W.tag (W.workspaces ws))
    in counterexample (show ws) $ restoredTags === L.sort allTags

-- === PARK-CORNER DETECTION (multi-monitor) ===
--
-- 'frameIsParked' answers "is this should-be-hidden window still
-- parked, or has it drifted back on-screen?" A false "yes" means the
-- window never gets re-parked and stays visible.
--
-- The regression these pin: the test used to be "x is at or past SOME
-- screen's right edge", which on a side-by-side layout is satisfied by
-- every ordinary window on the right-hand display — its left edge IS the
-- left display's right edge. Windows tiled on the second monitor were
-- therefore reported as parked and never hidden on a workspace switch.

-- The real septnesis layout: 3440-wide ultrawide at the origin, laptop
-- display butted against its right edge.
twoScreenSet :: TestStackSet
twoScreenSet = W.StackSet
    { W.current = W.Screen (wsp "a") (S 0) (SD (Rectangle 0 30 3440 1410))
    , W.visible = [W.Screen (wsp "b") (S 1) (SD (Rectangle 3440 147 1728 1085))]
    , W.hidden  = [wsp "c"]
    , W.floating = Map.empty
    }
  where wsp t = W.Workspace t (0 :: TestLayout) Nothing

parkedOnTwoScreens :: Rectangle -> Bool
parkedOnTwoScreens = frameIsParked (map (screenRect . W.screenDetail) (W.screens twoScreenSet))

-- A window hung off the first screen's free left edge is parked too. The
-- core picks that corner whenever a display sits to the right; a rule that
-- only knew the right edge re-parked such a window on every frame event.
prop_parkCorner_parked_off_left_edge :: Property
prop_parkCorner_parked_off_left_edge =
    parkedOnTwoScreens (Rectangle (-3439) 1439 3440 1410) === True

-- Three screens in a row with aligned bottoms: the middle screen's park
-- leaves a one-point row on its right neighbour and is still a park; a
-- window tiled on any of the three is not.
prop_parkCorner_three_in_a_row :: Property
prop_parkCorner_three_in_a_row =
    let rects = map (screenRect . snd) threeScreens
    in conjoin
        [ frameIsParked rects (Rectangle 1999 799 400 300) === True
        , frameIsParked rects (Rectangle (-399) 799 400 300) === True
        , frameIsParked rects (Rectangle 2999 799 400 300) === True
        , conjoin [ frameIsParked rects r === False | r <- rects ]
        , frameIsParked rects (Rectangle 1000 0 500 800) === False
        ]

-- A window filling the second monitor is NOT parked, even though its
-- origin sits exactly on the first monitor's right edge.
prop_parkCorner_tiled_on_second_screen :: Property
prop_parkCorner_tiled_on_second_screen =
    parkedOnTwoScreens (Rectangle 3440 147 1728 1085) === False

-- Neither is a half-width tile on the second monitor.
prop_parkCorner_half_tile_on_second_screen :: Property
prop_parkCorner_half_tile_on_second_screen =
    parkedOnTwoScreens (Rectangle 4304 147 864 1085) === False

-- A window parked in the first screen's corner IS parked: only a 1px
-- column overlaps, and the frame hangs below the second display.
prop_parkCorner_parked_on_first_screen :: Property
prop_parkCorner_parked_on_first_screen =
    parkedOnTwoScreens (Rectangle 3439 1439 3440 1410) === True

-- So is one parked in the second screen's corner.
prop_parkCorner_parked_on_second_screen :: Property
prop_parkCorner_parked_on_second_screen =
    parkedOnTwoScreens (Rectangle 5167 1231 1728 1085) === True

-- The fullscreen-transition sweep re-fits a window flush against a
-- screen's right edge (x = screenRight - width). That is drift, not a
-- park, and must trigger a re-assert.
prop_parkCorner_rejects_unpark_sweep :: Property
prop_parkCorner_rejects_unpark_sweep =
    parkedOnTwoScreens (Rectangle 0 33 3440 1410) === False

-- === RESCREEN (display reconfiguration) ===
--
-- 'reassignScreens' runs on every macOS
-- @didChangeScreenParametersNotification@ — which fires for resolution
-- changes, display sleep and menu-bar geometry, not just plug/unplug.
-- It therefore has to be a no-op when the screen set is unchanged. The
-- regression these pin: the old implementation rebuilt the assignment
-- from @current : visible ++ hidden@ and gave the head to screen 0, so
-- with focus on the secondary monitor every notification swapped the
-- two displays' workspaces, and windows ping-ponged between monitors.

detailsOf :: TestStackSet -> [(ScreenId, ScreenDetail)]
detailsOf ss = [ (W.screen s, W.screenDetail s) | s <- W.current ss : W.visible ss ]

-- Re-running with the screen set unchanged changes nothing at all.
prop_reassignScreens_unchanged_is_identity :: TestStackSet -> Property
prop_reassignScreens_unchanged_is_identity ss =
    let details = L.sortOn fst (detailsOf ss)
    in case reassignScreens details ss of
        Nothing  -> property False
        Just ss' -> conjoin
            [ W.currentTag ss' === W.currentTag ss
            , W.screen (W.current ss') === W.screen (W.current ss)
            , screenAssignment ss' === screenAssignment ss
            ]

-- Every surviving screen id keeps the workspace it was displaying —
-- the property the ping-pong bug violated.
prop_reassignScreens_preserves_assignment :: TestStackSet -> Property
prop_reassignScreens_preserves_assignment ss =
    let details = L.sortOn fst (detailsOf ss)
    in case reassignScreens details ss of
        Nothing  -> property False
        Just ss' -> screenAssignment ss' === screenAssignment ss

-- No window is lost or duplicated across a reconfiguration.
prop_reassignScreens_invariant :: TestStackSet -> Property
prop_reassignScreens_invariant ss =
    let details = L.sortOn fst (detailsOf ss)
    in case reassignScreens details ss of
        Nothing  -> property False
        Just ss' -> conjoin
            [ property (invariant ss')
            , L.sort (W.allWindows ss') === L.sort (W.allWindows ss)
            ]

-- Unplugging the focused monitor must still leave exactly one current
-- screen, drawn from the survivors, with nothing lost.
prop_reassignScreens_drop_focused_screen :: TestStackSet -> Property
prop_reassignScreens_drop_focused_screen ss =
    let details = L.sortOn fst (detailsOf ss)
        survivors = filter ((/= W.screen (W.current ss)) . fst) details
    in not (null survivors) ==>
        case reassignScreens survivors ss of
            Nothing  -> property False
            Just ss' -> conjoin
                [ property (invariant ss')
                , L.sort (W.allWindows ss') === L.sort (W.allWindows ss)
                , property (W.screen (W.current ss') `elem` map fst survivors)
                , L.sort (map W.screen (W.current ss' : W.visible ss'))
                    === L.sort (map fst survivors)
                ]

-- (screenId, workspace tag) for every displayed screen.
screenAssignment :: TestStackSet -> [(ScreenId, String)]
screenAssignment ss = L.sort
    [ (W.screen s, W.tag (W.workspace s)) | s <- W.current ss : W.visible ss ]

-- | The historic (broken) rescreen assignment, kept so the
-- bug-reproduction property below has something to fail against.
-- Rebuilds from @current : visible ++ hidden@ and hands the head to the
-- first screen — position-based, so the focused workspace is dragged to
-- screen 0 no matter which monitor it was on.
reassignScreensBroken
    :: [(ScreenId, ScreenDetail)] -> TestStackSet -> Maybe TestStackSet
reassignScreensBroken newDetails ss =
    case (screenWsps, newDetails) of
        (w:restWsps, (sid, sd):restDetails) -> Just ss
            { W.current = W.Screen w sid sd
            , W.visible = zipWith (\wsp (s, d) -> W.Screen wsp s d)
                                  restWsps restDetails
            , W.hidden  = newHidden
            }
        _ -> Nothing
  where
    allWsps = W.workspace (W.current ss)
            : map W.workspace (W.visible ss)
           ++ W.hidden ss
    (screenWsps, newHidden) = splitAt (length newDetails) allWsps

-- THE BUG REPRO. With focus on a monitor other than the first, the old
-- assignment moves the focused workspace to screen 0 — i.e. a bare
-- "screen parameters changed" notification teleports windows between
-- displays. The fixed 'reassignScreens' leaves the assignment alone.
prop_reassignScreens_fixes_the_swap :: TestStackSet -> Property
prop_reassignScreens_fixes_the_swap ss =
    let details = L.sortOn fst (detailsOf ss)
        focusedElsewhere = W.screen (W.current ss) /= fst (head details)
    in not (null details) && focusedElsewhere ==> conjoin
        [ counterexample "old code should have swapped the assignment"
            $ fmap screenAssignment (reassignScreensBroken details ss)
                =/= Just (screenAssignment ss)
        , counterexample "new code must preserve the assignment"
            $ fmap screenAssignment (reassignScreens details ss)
                === Just (screenAssignment ss)
        ]

-- ---------------------------------------------------------------------------
-- Re-manage routing: reclaimOrigin / unmanagedOrigin
--
-- mcmonad-core's reconcile sweep re-offers any live, manageable window
-- the brain isn't holding, so 'manage' now runs for windows that were
-- never really gone. 'freshReclaim' answers for the same CGWindowID
-- coming back, 'chooseOriginTag' for a replacement under a new one.
-- Getting it wrong is user-visible in both directions: too eager
-- and an unrelated window teleports onto a stale tag, too lax and every
-- reclaimed window piles onto whatever workspace is current.

originBase :: UTCTime
originBase = posixSecondsToUTCTime 1700000000

-- | An entry that is @age@ seconds old relative to 'originBase'.
aged :: String -> Int -> (String, UTCTime)
aged tag age = (tag, addUTCTime (negate (fromIntegral age)) originBase)

liveTags :: [String]
liveTags = ["1", "2", "3", "web", "chat"]

-- The pid heuristic: the Gecko destroy/recreate path.
prop_chooseOrigin_pid :: Int32 -> Property
prop_chooseOrigin_pid pid =
    chooseOriginTag originBase liveTags pid (Map.singleton pid (aged "chat" 1))
        === Just "chat"

-- An entry past its TTL is not a weaker answer, it is none.
prop_chooseOrigin_expired :: Int32 -> Property
prop_chooseOrigin_expired pid =
    chooseOriginTag originBase liveTags pid
        (Map.singleton pid (aged "chat" (round unmanagedOriginTTL + 1)))
        === Nothing

-- A tag the config no longer has must never be resurrected.
prop_chooseOrigin_rejects_dead_tag :: Int32 -> Property
prop_chooseOrigin_rejects_dead_tag pid =
    chooseOriginTag originBase liveTags pid
        (Map.singleton pid (aged "renamed-away" 1))
        === Nothing

-- No opinion for a genuinely new window.
prop_chooseOrigin_empty_is_nothing :: Int32 -> Property
prop_chooseOrigin_empty_is_nothing pid =
    chooseOriginTag originBase liveTags pid Map.empty === Nothing

-- The very window that left is recognised while its entry is fresh, and
-- no other window is, not even another of its process.
prop_freshReclaim_exact_and_fresh :: WindowRef -> WindowRef -> NonNegative Int -> Property
prop_freshReclaim_exact_and_fresh wr other (NonNegative age) =
    let entry = Map.singleton wr (aged "web" age)
    in freshReclaim originBase wr entry
            === (if age <= round reclaimOriginTTL then Just "web" else Nothing)
       .&&. (other /= wr ==> freshReclaim originBase other entry === Nothing)
       .&&. freshReclaim originBase wr { wrWindowId = wrWindowId wr + 1 } entry === Nothing

mkReclaims :: [(WindowRef, Int)] -> Map.Map WindowRef (String, UTCTime)
mkReclaims entries =
    Map.fromList [ (w, aged "1" (abs age)) | (w, age) <- entries ]

-- 'reclaimOrigin' is fed by *every* unmanage, so pruning must actually
-- bound it — a fullscreen Space transition can churn the whole desktop.
prop_pruneReclaims_respects_cap :: [(WindowRef, Int)] -> Property
prop_pruneReclaims_respects_cap entries =
    property $
        Map.size (pruneReclaims originBase (mkReclaims entries))
            <= reclaimOriginCap

prop_pruneReclaims_drops_expired :: [(WindowRef, Int)] -> Property
prop_pruneReclaims_drops_expired entries =
    property $ all withinTTL
        (Map.elems (pruneReclaims originBase (mkReclaims entries)))
  where
    withinTTL (_, at) = diffUTCTime originBase at <= reclaimOriginTTL

-- Pruning is not allowed to lose a fresh entry that fits under the cap;
-- a dropped reclaim silently degrades to "lands on the current
-- workspace", which is the bug this map exists to prevent.
prop_pruneReclaims_keeps_fresh :: [WindowRef] -> Property
prop_pruneReclaims_keeps_fresh ws =
    length ws <= reclaimOriginCap ==>
        pruneReclaims originBase m === m
  where
    m = mkReclaims [ (w, 0) | w <- ws ]

-- === Destroy/create burst coalescing: in-place identity replace ===
--
-- replaceWindowIdentity rewrites one WindowRef to another everywhere it
-- appears, in place, so a window that's inheriting another's position
-- doesn't get reinserted at the top of the stack the way delete+insert
-- would. These properties pin exactly that: identical shape, substituted
-- identity, nothing else moved.

prop_replaceWindowIdentity_noop_when_equal :: WindowRef -> TestStackSet -> Bool
prop_replaceWindowIdentity_noop_when_equal w x =
    replaceWindowIdentity w w x == x

prop_replaceWindowIdentity_noop_when_absent :: WindowRef -> WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_noop_when_absent old new x =
    not (W.member old x) ==> replaceWindowIdentity old new x == x

-- | 'old' is drawn from the stack's own windows, not generated
-- independently — 'WindowRef's Arbitrary range is wide enough that an
-- independently-drawn 'old' almost never lands among a given
-- 'TestStackSet's (narrower-range) windows, so a '==>' guard on
-- membership would discard nearly every case instead of exercising it.
withMember :: (WindowRef -> WindowRef -> TestStackSet -> Property) -> WindowRef -> TestStackSet -> Property
withMember k new x =
    not (null (W.allWindows x)) ==>
        forAll (elements (W.allWindows x)) $ \old ->
            freshWindow new x ==> k old new x

prop_replaceWindowIdentity_invariant :: WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_invariant = withMember $ \old new x ->
    property $ invariant (replaceWindowIdentity old new x)

prop_replaceWindowIdentity_swaps_membership :: WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_swaps_membership = withMember $ \old new x ->
    let x' = replaceWindowIdentity old new x
    in property $ W.member new x' && not (W.member old x')

prop_replaceWindowIdentity_preserves_count :: WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_preserves_count = withMember $ \old new x ->
    property $ length (W.allWindows (replaceWindowIdentity old new x)) == length (W.allWindows x)

-- | The real point of this function: every workspace's stack is
-- substituted in place, not rebuilt — same positions, same up/down
-- order, same focus, just with the old ref swapped for the new one.
prop_replaceWindowIdentity_preserves_position :: WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_preserves_position = withMember $ \old new x ->
    let x' = replaceWindowIdentity old new x
    in stacksByTag x' === map (substStack old new) (stacksByTag x)
  where
    stacksByTag ss = [ (W.tag w, W.stack w) | w <- W.workspaces ss ]
    substStack o n (tag, stk) = (tag, fmap (substWindows o n) stk)
    substWindows o n stk = stk
        { W.focus = sub o n (W.focus stk)
        , W.up    = map (sub o n) (W.up stk)
        , W.down  = map (sub o n) (W.down stk)
        }
    sub o n w = if w == o then n else w

prop_replaceWindowIdentity_rekeys_floating :: WindowRef -> TestStackSet -> Property
prop_replaceWindowIdentity_rekeys_floating = withMember $ \old new x ->
    let rect = W.RationalRect 0.2 0.3 0.5 0.4
        xFloat = x { W.floating = Map.insert old rect (W.floating x) }
        x' = replaceWindowIdentity old new xFloat
    in property $ Map.lookup new (W.floating x') == Just rect
        && not (Map.member old (W.floating x'))

-- Collect all properties

-- === LAZY RESTORE: pending windows ===
--
-- On 2026-08-28 a daemon restart while the display was asleep answered
-- the startup enumeration with zero windows. The restore concluded all
-- 21 saved windows were dead, deleted them, persisted the emptied
-- snapshot, and then managed the same windows as brand-new ones onto
-- the current workspace as the daemon's sweep re-reported them. Every
-- workspace assignment was lost. The properties below pin the
-- replacement: an unconfirmed saved window is held aside with its
-- placement and put back exactly where it was when it is reported —
-- whatever subset returns, in whatever order.

-- | A StackSet plus a random subset of its windows playing "what the
-- daemon enumerated"; everything else is pending.
genPendingCase :: Gen (TestStackSet, Set.Set WindowRef)
genPendingCase = do
    ws <- arbitrary
    live <- sublistOf (W.allWindows ws)
    return (ws, Set.fromList live)

-- The split is exact: confirmed windows stay, every other saved window
-- is pending, nothing is in both places and nothing is lost.
prop_pending_partition_is_exact :: Property
prop_pending_partition_is_exact = forAll genPendingCase $ \(ws, live) ->
    let (ws', pend) = partitionPending live ws
        kept = Set.fromList (W.allWindows ws')
        pendingKeys = Map.keysSet pend
    in counterexample ("kept=" ++ show kept ++ " pending=" ++ show pendingKeys) $
       (kept `Set.union` pendingKeys === Set.fromList (W.allWindows ws))
       .&&. Set.null (kept `Set.intersection` pendingKeys)
       .&&. kept `Set.isSubsetOf` live

-- Putting every pending window back reproduces the saved StackSet
-- exactly: same workspaces, same order, same focus, same floating map.
-- This is also the guarantee behind persisting pending windows on their
-- workspaces — the file written mid-restore equals the one loaded.
prop_pending_merge_is_identity :: Property
prop_pending_merge_is_identity = forAll genPendingCase $ \(ws, live) ->
    let (ws', pend) = partitionPending live ws
    in mergePending pend ws' === ws

-- Windows come back one at a time, in whatever order the daemon's sweep
-- reports them; the result must not depend on that order.
prop_pending_place_order_independent :: Property
prop_pending_place_order_independent = forAll genPendingCase $ \(ws, live) ->
    let (ws', pend) = partitionPending live ws
    in forAll (shuffle (Map.toList pend)) $ \order ->
        foldl (\acc (w, pw) -> fromMaybe acc (placePending w pw acc)) ws' order
        === ws

-- Placing a window that is already a member changes nothing — a
-- pending entry that outlived its own return is harmless.
prop_pending_place_member_is_identity :: Property
prop_pending_place_member_is_identity = forAll genPendingCase $ \(ws, live) ->
    let (_, pend) = partitionPending live ws
    in conjoin [ placePending w pw ws === Just ws | (w, pw) <- Map.toList pend ]

-- A pending window whose workspace no longer exists is refused, so the
-- caller can fall through to the manage hook instead of inventing a
-- placement.
prop_pending_place_unknown_tag_refused :: Property
prop_pending_place_unknown_tag_refused = forAll genPendingCase $ \(ws, live) ->
    let (ws', pend) = partitionPending live ws
    in conjoin
        [ placePending w pw { pwTag = "no-such-workspace" } ws' === Nothing
        | (w, pw) <- Map.toList pend
        ]

-- Pending placements survive a save/load cycle: the snapshot written
-- with pending windows merged in re-derives the identical pending set
-- when it is loaded against the same enumeration.
prop_pending_survives_save_load :: Property
prop_pending_survives_save_load = forAll genPendingCase $ \(ws, live) ->
    let (ws', pend) = partitionPending live ws
        aff = Map.fromList [ (W.tag (W.workspace s), W.screen s) | s <- W.screens ws ]
        ser = windowSetToSerial (mergePending pend ws') aff [] 1
        tags = map W.tag (W.workspaces ws)
        screens = [ (W.screen s, W.screenDetail s) | s <- W.screens ws ]
        ws2 :: TestStackSet
        ws2 = serialToWindowSet (0 :: Int) tags screens ser
        (_, pend2) = partitionPending live ws2
    in pend2 === pend

-- A timer keeps its full interval across restarts, even if little time remains.
-- Reading the previous timer record must also preserve the surrounding snapshot.
prop_timer_persistence :: String -> Positive Int -> Property
prop_timer_persistence label (Positive seconds) =
    let timer = Timer 42 label 1001 "work" (Just (fromIntegral seconds))
        legacy = "SerialState {ssVersion = 3, ssStacks = [(\"work\",Just (SerStack {ssFocus = 7, ssUp = [], ssDown = [8]}))], ssCurrentTag = \"work\", ssFloating = [], ssAffinity = [(\"work\",0)], ssTimers = [Timer {tmId = 42, tmLabel = \"check\", tmFireAt = 1001.0, tmWorkspace = \"work\"}], ssNextTimerId = 43}"
        expected = SerialState 3 [("work", Just (SerStack 7 [] [8]))]
                     "work" [] [("work", 0)] [Timer 42 "check" 1001 "work" Nothing] 43
    in conjoin
        [ readMaybe (show timer) === Just timer
        , (readMaybe legacy :: Maybe (SerialState Int)) === Just expected
        , readMaybe (show expected) === Just expected
        ]

-- The OCR-index switch is the one config bit the daemon acts on without
-- ever answering; the wire name is the whole contract.
prop_ocr_index_wire :: Bool -> Property
prop_ocr_index_wire on =
    let json = BL.unpack (Aeson.encode (SetOcrIndex on))
    in conjoin
        [ counterexample json (property ("\"cmd\":\"set-ocr-index\"" `L.isInfixOf` json))
        , counterexample json (property (("\"on\":" ++ (if on then "true" else "false")) `L.isInfixOf` json))
        ]

-- The overlay screen entry carries its isActive flag on the wire
prop_overlayScreen_wire_is_active :: Bool -> Property
prop_overlayScreen_wire_is_active active =
    let json = BL.unpack (Aeson.encode (OverlayScreenEntry 0 (Rectangle 0 0 1 1) "1" active []))
    in counterexample json (property (("\"isActive\":" ++ (if active then "true" else "false")) `L.isInfixOf` json))

-- Every focus query is answered; the "nothing focused" answer decodes.
prop_focus_query_empty_wire :: Bool
prop_focus_query_empty_wire =
    case Aeson.eitherDecode (BL.pack "{\"event\":\"focused-window-query-empty\"}") of
        Right FocusedWindowQueryEmpty -> True
        _ -> False

prop_title_changed_wire :: Bool
prop_title_changed_wire =
    case Aeson.eitherDecode (BL.pack "{\"event\":\"window-title-changed\",\"windowId\":7,\"pid\":42,\"title\":\"HMRC tax filing system in Rust\"}") of
        Right (WindowTitleChanged 7 42 (Just title)) -> title == T.pack "HMRC tax filing system in Rust"
        _ -> False

-- ---------------------------------------------------------------------------
-- Workspace → screen affinity

affinityRules' :: [AffinityRule]
affinityRules' =
    [ Pin Tertiary ["a"], Pin Secondary ["o"]
    , SplitAcross [Tertiary, Secondary] ["7", "8", "9", "0"] ]

roleSet :: [ScreenRole] -> Set.Set ScreenRole
roleSet = Set.fromList

prop_affinity_pin_falls_back_to_primary :: Bool
prop_affinity_pin_falls_back_to_primary =
    resolveAffinity affinityRules' (roleSet [Primary, Secondary, Tertiary]) "a" == Tertiary
    && resolveAffinity affinityRules' (roleSet [Primary, Secondary]) "a" == Primary
    && resolveAffinity affinityRules' (roleSet [Primary, Tertiary]) "o" == Primary
    && resolveAffinity affinityRules' (roleSet [Primary, Secondary]) "o" == Secondary

-- 7 8 → Tertiary and 9 0 → Secondary with both; with one attached the
-- last half goes there and the first half returns to Primary.
prop_affinity_split_deals_last_chunks_to_attached :: Bool
prop_affinity_split_deals_last_chunks_to_attached =
    and [ r [Primary, Secondary, Tertiary] == [Tertiary, Tertiary, Secondary, Secondary]
        , r [Primary, Tertiary]            == [Primary, Primary, Tertiary, Tertiary]
        , r [Primary, Secondary]           == [Primary, Primary, Secondary, Secondary]
        , r [Primary]                      == [Primary, Primary, Primary, Primary]
        ]
  where r present = map (resolveAffinity affinityRules' (roleSet present)) ["7", "8", "9", "0"]

prop_affinity_undeclared_is_primary :: String -> Property
prop_affinity_undeclared_is_primary tag =
    tag `notElem` ["a", "o", "7", "8", "9", "0"] ==>
        resolveAffinity affinityRules' (roleSet [minBound .. maxBound]) tag == Primary

prop_splitChunks_covers_evenly :: Positive Int -> [Int] -> Bool
prop_splitChunks_covers_evenly (Positive n) xs =
    let cs = splitChunks n xs
    in concat cs == xs
       && length cs == max 1 n
       && all (\c -> length c <= (length xs + n - 1) `div` n) cs

-- Three screens showing 1 2 3; the rest hidden.
threeScreens :: [(ScreenId, ScreenDetail)]
threeScreens = [ (S i, SD (Rectangle (fromIntegral i * 1000) 0 1000 800)) | i <- [0 .. 2] ]

rolesPST :: Map.Map ScreenId ScreenRole
rolesPST = Map.fromList [(S 0, Primary), (S 1, Secondary), (S 2, Tertiary)]

tags9 :: [String]
tags9 = ["1", "2", "3", "7", "8", "9", "0", "a", "o"]

fixture3 :: TestStackSet
fixture3 = W.new 0 tags9 (map snd threeScreens)

prop_viewOn_shows_on_target_and_focuses :: Bool
prop_viewOn_shows_on_target_and_focuses =
    let ws = viewOn (S 2) "a" fixture3
    in W.lookupWorkspace (S 2) ws == Just "a"
       && W.screen (W.current ws) == S 2
       && W.lookupWorkspace (S 0) ws == Just "1"
       && W.lookupWorkspace (S 1) ws == Just "2"
       && "3" `elem` map W.tag (W.hidden ws)
       && invariant ws

-- "3" is on S 2; viewing it on S 1 moves it there and "2" takes S 2.
prop_viewOn_moves_a_workspace_visible_elsewhere :: Bool
prop_viewOn_moves_a_workspace_visible_elsewhere =
    let ws = viewOn (S 1) "3" fixture3
    in W.lookupWorkspace (S 1) ws == Just "3"
       && W.lookupWorkspace (S 2) ws == Just "2"
       && W.screen (W.current ws) == S 1
       && invariant ws

prop_viewOn_on_its_own_screen_only_focuses :: Bool
prop_viewOn_on_its_own_screen_only_focuses =
    viewOn (S 1) "2" fixture3 == W.view "2" fixture3

prop_placeForRoles_fills_role_screens :: Bool
prop_placeForRoles_fills_role_screens =
    let ws  = placeForRoles affinityRules' rolesPST Map.empty tags9 fixture3
        res = resolveAffinity affinityRules' (roleSet [Primary, Secondary, Tertiary])
    in fmap res (W.lookupWorkspace (S 1) ws) == Just Secondary
       && fmap res (W.lookupWorkspace (S 2) ws) == Just Tertiary
       && W.lookupWorkspace (S 0) ws == Just "1"          -- the user's screen is untouched
       && W.screen (W.current ws) == S 0
       && invariant ws

prop_placeForRoles_prefers_last_shown :: Bool
prop_placeForRoles_prefers_last_shown =
    let lastOn = Map.fromList [(Tertiary, "a"), (Secondary, "o")]
        ws = placeForRoles affinityRules' rolesPST lastOn tags9 fixture3
    in W.lookupWorkspace (S 2) ws == Just "a" && W.lookupWorkspace (S 1) ws == Just "o"

prop_placeForRoles_idempotent :: Bool
prop_placeForRoles_idempotent =
    let f    = placeForRoles affinityRules' rolesPST Map.empty tags9
        once = f fixture3
    in f once == once

-- a lives on the tertiary screen; unplug it and a is hidden and views on
-- the primary; plug it back and a returns to it.
prop_affinity_unplug_replug_round_trip :: Bool
prop_affinity_unplug_replug_round_trip =
    let lastOn  = Map.fromList [(Tertiary, "a")]
        start   = placeForRoles affinityRules' rolesPST lastOn tags9 fixture3
        rolesPS = Map.fromList [(S 0, Primary), (S 1, Secondary)]
        gone    = case reassignScreens (take 2 threeScreens) start of
                      Just ws -> placeForRoles affinityRules' rolesPS lastOn tags9 ws
                      Nothing -> error "no screens"
        aHidden   = "a" `elem` map W.tag (W.hidden gone)
        onPrimary = W.lookupWorkspace (S 0) (viewOn (S 0) "a" gone) == Just "a"
        back      = case reassignScreens threeScreens gone of
                      Just ws -> placeForRoles affinityRules' rolesPST lastOn tags9 ws
                      Nothing -> error "no screens"
    in W.lookupWorkspace (S 2) start == Just "a"
       && aHidden && onPrimary
       && W.lookupWorkspace (S 2) back == Just "a"
       && invariant back

-- "2" (a primary workspace) sits on the secondary screen as overflow; viewing
-- it from the primary swaps it home and would strand "1" on the secondary —
-- the placement pass refills the secondary with a hidden secondary workspace.
prop_view_then_place_refills_displaced_screen :: Bool
prop_view_then_place_refills_displaced_screen =
    let ws = placeForRoles affinityRules' rolesPST Map.empty tags9 (viewOn (S 0) "2" fixture3)
        res = resolveAffinity affinityRules' (roleSet [Primary, Secondary, Tertiary])
    in W.lookupWorkspace (S 0) ws == Just "2"
       && W.screen (W.current ws) == S 0
       && fmap res (W.lookupWorkspace (S 1) ws) == Just Secondary
       && "1" `elem` map W.tag (W.hidden ws)
       && invariant ws

-- With no hidden secondary workspace left, a secondary workspace stranded on
-- another screen is pulled back; the screen it leaves then takes its own.
prop_place_pulls_back_stranded_role_mate :: Bool
prop_place_pulls_back_stranded_role_mate =
    let rules = [Pin Tertiary ["a"], Pin Secondary ["o"]]
        tags  = ["1", "2", "o", "a", "3"]          -- S0 "1", S1 "2", S2 "o"; a, 3 hidden
        ws0   = W.new 0 tags (map snd threeScreens) :: TestStackSet
        ws    = placeForRoles rules rolesPST Map.empty tags ws0
    in W.lookupWorkspace (S 1) ws == Just "o"
       && W.lookupWorkspace (S 2) ws == Just "a"
       && W.lookupWorkspace (S 0) ws == Just "1"
       && W.screen (W.current ws) == S 0
       && invariant ws

-- Focusing a window on a hidden workspace shows that workspace on its
-- role's screen, wherever focus was, and leaves every screen on a
-- workspace of its own role.
prop_focusByRole_hidden_lands_on_role_screen :: Property
prop_focusByRole_hidden_lands_on_role_screen =
    forAll (elements [S 0, S 1, S 2]) $ \from ->
    forAll (elements [("3", S 0), ("p", S 1), ("b", S 2)]) $ \(tag, home) ->
        let rules = [Pin Secondary ["o", "p"], Pin Tertiary ["a", "b"]]
            tags  = ["1", "o", "a", "3", "p", "b"]     -- S0 "1", S1 "o", S2 "a"; rest hidden
            w     = WindowRef 77 7
            base  = W.new 0 tags (map snd threeScreens) :: TestStackSet
            ws1   = W.shiftWin tag w (W.insertUp w base)
            ws0   = W.view (fromMaybe "1" (W.lookupWorkspace from ws1)) ws1
            ws    = focusByRole rules rolesPST Map.empty tags w ws0
            resolved = resolveAffinity rules (Set.fromList (Map.elems rolesPST))
            shown x = map (\s -> (W.screen s, W.tag (W.workspace s))) (W.screens x)
        in counterexample (show (from, tag, shown ws)) $ conjoin
            [ W.peek ws === Just w
            , W.lookupWorkspace home ws === Just tag
            , W.screen (W.current ws) === home
            , property (all (\(sid, t) -> Just (resolved t) == Map.lookup sid rolesPST) (shown ws))
            , property (invariant ws)
            ]

-- Focusing a window that is already on a screen moves no workspace.
prop_focusByRole_visible_moves_nothing :: Bool
prop_focusByRole_visible_moves_nothing =
    let rules = [Pin Secondary ["o"], Pin Tertiary ["a"]]
        tags  = ["1", "o", "a", "3"]
        w     = WindowRef 77 7
        base  = W.new 0 tags (map snd threeScreens) :: TestStackSet
        ws0   = W.view "1" (W.insertUp w (W.view "a" base))
        ws    = focusByRole rules rolesPST Map.empty tags w ws0
        shown x = L.sort (map (\s -> (W.screen s, W.tag (W.workspace s))) (W.screens x))
    in W.peek ws == Just w && W.screen (W.current ws) == S 2 && shown ws == shown ws0

-- A front-app notification starts with only a PID, but the AX query that
-- follows returns one exact WindowRef. Once refined, two windows sharing a
-- PID must remain distinguishable even when one is on the current screen.
prop_focusByRole_confirmed_window_beats_same_pid :: Bool
prop_focusByRole_confirmed_window_beats_same_pid =
    let tags      = ["1", "2"]
        samePid   = 7
        here      = WindowRef 70 samePid
        confirmed = WindowRef 71 samePid
        otherApp  = WindowRef 72 8
        base      = W.new 0 tags (take 2 (map snd threeScreens)) :: TestStackSet
        withHere  = W.insertUp here base
        withOther = W.insertUp otherApp withHere
        ws0       = W.view "1" (W.insertUp confirmed (W.view "2" withOther))
        ws        = focusByRole [] (Map.fromList [(S 0, Primary), (S 1, Secondary)])
                                Map.empty tags confirmed ws0
    in W.peek ws == Just confirmed
       && W.screen (W.current ws) == S 1
       && W.lookupWorkspace (S 0) ws == Just "1"
       && W.lookupWorkspace (S 1) ws == Just "2"

-- The state kept beside the main file survives its JSON form.
prop_extras_round_trip :: [(String, NonNegative Int)] -> [(WindowRef, ScreenDetail)] -> Property
prop_extras_round_trip learned natives =
    let extras = StateExtras (Map.fromList [ (t, S n) | (t, NonNegative n) <- learned ])
                             (Map.fromList [ (w, r) | (w, SD r) <- natives ]) Nothing
    in decodeExtras (encodeExtras extras) === Right extras

-- An extras file from another version is refused, not half-read.
prop_extras_other_version_refused :: Bool
prop_extras_other_version_refused =
    case decodeExtras (BL.pack "{\"version\":999,\"learnedAffinity\":[],\"nativeFloats\":[]}") of
        Left _  -> True
        Right _ -> False

-- Entries the main state no longer backs are dropped; the rest are kept.
prop_extras_prune :: Bool
prop_extras_prune =
    let w1 = WindowRef 1 1; w2 = WindowRef 2 2
        r  = Rectangle 0 0 10 10
        extras = StateExtras (Map.fromList [("a", S 0), ("gone", S 1)])
                             (Map.fromList [(w1, r), (w2, r)])
                             (Just (SavedLayouts "Full" (Map.singleton "gone" "old")))
    in pruneExtras (Set.fromList ["a", "b"]) (Set.fromList [w1]) extras
        == StateExtras (Map.fromList [("a", S 0)]) (Map.fromList [(w1, r)])
                       (Just (SavedLayouts "Full" Map.empty))

-- However a hidden window's reports are spaced, it is parked again at most
-- 'maxParkRetries' times in any second that starts with a retry, and the
-- first report after a quiet second is always answered.
prop_parkRetry_bounded :: [NonNegative Int] -> Property
prop_parkRetry_bounded gaps =
    let times = scanl (\t (NonNegative ms) -> addUTCTime (fromIntegral (ms `mod` 1500) / 1000) t) originBase gaps
        step (asked, answered) t = case parkRetry t asked of
            Just r  -> (Just r, (t, r) : answered)
            Nothing -> (asked, answered)
        (_, retries) = foldl step (Nothing, []) times
        perSecond = Map.fromListWith (+) [ (prSince r, 1 :: Int) | (_, r) <- retries ]
        quiet = [ t | (s, t) <- zip times (drop 1 times), diffUTCTime t s >= 1 ]
    in counterexample (show perSecond) (all (<= maxParkRetries) perSecond)
       .&&. all (\(t, r) -> diffUTCTime t (prSince r) < 1) retries
       .&&. all (`elem` map fst retries) quiet

-- A native float stays one while it floats or waits to be restored, and no
-- longer; the frame recorded for it is not touched.
prop_stillNative :: [(NonNegative Int, Bool, Bool)] -> Property
prop_stillNative windows' =
    let natives  = Map.fromList [ (w, show w) | (w, _, _) <- entries ]
        pending  = Map.fromList [ (w, ()) | (w, _, True) <- entries ]
        floats   = [ w | (w, True, _) <- entries ]
        entries  = L.nubBy (\(a, _, _) (b, _, _) -> a == b)
                       [ (w, floated, held) | (NonNegative w, floated, held) <- windows' ]
        ws = foldr (\w -> W.float w (W.RationalRect 0 0 1 1) . W.insertUp w)
                   (W.new () ["a", "b"] (map snd twoScreens)) floats
    in stillNative ws pending natives
        === Map.fromList [ (w, show w) | (w, floated, held) <- entries, floated || held ]

prop_workspace_layouts_survive_restart :: Property
prop_workspace_layouts_survive_restart = forAll (choose (1, 95 :: Int)) $ \percent ->
    let layout side fraction = Layout (Choose side Full (Mirror (Layout (Tall 1 0.03 fraction))))
        def = layout CL 0.5
        tags = ["b", "n", "other"]
        original = W.new def tags (map snd twoScreens)
        changed = W.mapWorkspace (\w ->
            if W.tag w == "b" then w else w { W.layout = layout CR
                (if W.tag w == "n" then 0.7 else fromIntegral percent / 100) }) original
        saved = snapshotLayouts (Text.pack (show def)) changed
        extras = noExtras { seLayouts = Just saved }
        rebuilt = serialToWindowSet def tags twoScreens (windowSetToSerial changed Map.empty [] 1)
        states = Map.fromList . map (\w -> (W.tag w, show (W.layout w))) . W.workspaces
        damaged = saved { slOverrides = Map.insert "n" "invalid layout" (slOverrides saved) }
        newDefault = layout CL 0.6
        reconfigured = W.mapLayout (const newDefault) rebuilt
        oldJson = "{\"version\":1,\"learnedAffinity\":[],\"nativeFloats\":[]}"
        mixedJson = "{\"version\":1,\"learnedAffinity\":[{\"tag\":\"b\",\"screen\":1}],\"nativeFloats\":[],\"layouts\":{\"default\":\"Full\",\"workspaces\":{\"n\":false,\"b\":\"Full\"}}}"
    in conjoin
        [ fmap (\e -> states (restoreLayouts def (seLayouts e) rebuilt))
               (decodeExtras (encodeExtras extras)) === Right (states changed)
        , states (restoreLayouts def (Just damaged) rebuilt) === Map.insert "n" (show def) (states changed)
        , states (restoreLayouts newDefault (Just saved) reconfigured) === states reconfigured
        , decodeExtras oldJson === Right noExtras
        , decodeExtras mixedJson === Right (StateExtras (Map.singleton "b" (S 1)) Map.empty
                                               (Just (SavedLayouts "Full" (Map.singleton "b" "Full"))))
        ]

prop_role_names_round_trip :: Bool
prop_role_names_round_trip =
    all (\r -> parseRole (roleName r) == Just r) [minBound .. maxBound]
    && parseRole "left" == Nothing

prop_event_logs_redact_content :: String -> Bool
prop_event_logs_redact_content content =
    let secret = "private-window-content-" ++ content
        info = (mkWindowInfo 7 11) { wiTitle = Just (Text.pack secret), wiAppName = Just (Text.pack secret) }
        events = [ WindowCreated info, QueryWindowsResponse [info]
                 , MenuViewWorkspace secret, TimerStart 60 secret
                 , TimerSnooze 60 secret secret, TimerDismiss secret secret
                 , TimerJump secret secret, IgnoredEvent (Text.pack secret) ]
        logs = unlines (map eventLogSummary events)
    in not (secret `L.isInfixOf` logs)
       && "WindowCreated (7,11)" `L.isInfixOf` logs

prop_decode_error_redacts_content :: String -> Bool
prop_decode_error_redacts_content content =
    let secret = "private-window-content-" ++ content
        wire = BL.toStrict $ Aeson.encode $ Aeson.object
            [ "event" Aeson..= ("window-created" :: String)
            , "windowId" Aeson..= secret, "title" Aeson..= secret ]
    in case decodeEvent wire of
         Left message -> not (secret `L.isInfixOf` message)
                         && "withheld for privacy" `L.isInfixOf` message
         Right _ -> False

-- Full layout: only the focused window gets a rect
prop_fullLayout_places_only_focused :: WindowRef -> [WindowRef] -> [WindowRef] -> ScreenDetail -> Bool
prop_fullLayout_places_only_focused f up down (SD r) =
    pureLayout Full r (W.Stack f up down) == [(f, r)]

-- Destroy/recreate route wins over a pinning manage-hook transform
prop_placeManaged_origin_beats_hook :: TestStackSet -> WindowRef -> Property
prop_placeManaged_origin_beats_hook ss w =
    not (W.member w ss) ==>
    forAll (elements tags) $ \origin -> forAll (elements tags) $ \pin ->
        W.findTag w (placeManaged w (Just origin) (W.shiftWin pin w) ss) == Just origin
  where tags = map W.tag (W.workspaces ss)

-- With no origin, the manage hook alone places a new window
prop_placeManaged_no_origin_is_hook :: TestStackSet -> WindowRef -> Property
prop_placeManaged_no_origin_is_hook ss w =
    not (W.member w ss) ==>
    forAll (elements tags) $ \pin ->
        placeManaged w Nothing (W.shiftWin pin w) ss
            == W.shiftWin pin w (W.insertUp w ss)
  where tags = map W.tag (W.workspaces ss)

-- An ignored window's identity is on the wire for the per-screen query
prop_overlayIgnored_wire :: Word32 -> Int32 -> Property
prop_overlayIgnored_wire wid pid =
    let json = BL.unpack (Aeson.encode (OverlayIgnoredWindow wid pid))
    in counterexample json $ property $
        ("\"windowId\":" ++ show wid) `L.isInfixOf` json && ("\"pid\":" ++ show pid) `L.isInfixOf` json

-- Raising after a pass: nothing unless something came on screen; then the
-- new tiles, then every visible float, each window once.
prop_raiseOrder :: [WindowRef] -> [WindowRef] -> [WindowRef] -> Property
prop_raiseOrder fs extra shownRaw =
    let floats  = Set.fromList fs
        shown   = L.nub shownRaw
        visible = L.nub (shown ++ extra ++ fs)
        order   = raiseOrder floats shown visible
        (tiles, tops) = span (`Set.notMember` floats) order
    in conjoin
        [ raiseOrder floats [] visible === []
        , not (null shown) ==> conjoin
            [ tiles === filter (`Set.notMember` floats) shown
            , tops === filter (`Set.member` floats) visible
            , L.nub order === order
            ]
        ]

-- Parking after a pass: orphans always, leavers only when the visible set changed
prop_windowsToPark_unchanged_parks_orphans :: [WindowRef] -> [WindowRef] -> Bool
prop_windowsToPark_unchanged_parks_orphans leaving orphaned =
    windowsToPark False leaving orphaned == orphaned

prop_windowsToPark_changed_parks_both :: [WindowRef] -> [WindowRef] -> Bool
prop_windowsToPark_changed_parks_both leaving orphaned =
    windowsToPark True leaving orphaned == leaving ++ orphaned

-- Same-pid destroy/create bursts: one of each pairs, in either arrival order
prop_pairBurst_pairs_either_order :: TestStackSet -> Property
prop_pairBurst_pairs_either_order ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            summary = fmap (\(o, wi, rest) -> (o, wiWindowId wi, null rest))
        in conjoin
            [ summary (pairBurst ss pid [created, destroyed]) === Just (old, newId, True)
            , summary (pairBurst ss pid [destroyed, created]) === Just (old, newId, True)
            ]

-- A pairing needs exactly one create and one destroy for the pid
prop_pairBurst_needs_both_halves :: TestStackSet -> Property
prop_pairBurst_needs_both_halves ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            other = WindowCreated (mkWindowInfo (newId + 1) pid)
        in conjoin
            [ isNothing (pairBurst ss pid [created])
            , isNothing (pairBurst ss pid [destroyed])
            , isNothing (pairBurst ss pid [created, other, destroyed])
            ]

-- A duplicate create for a live sibling cannot inherit the closing
-- window's place. The ordinary handlers will dispose of just the old one.
prop_pairBurst_keeps_live_sibling :: Bool
prop_pairBurst_keeps_live_sibling =
    let old = WindowRef 1 42
        sibling = WindowRef 2 42
        ss = W.insertUp old (W.insertUp sibling fixture3)
        created = WindowCreated (mkWindowInfo 2 42)
        destroyed = WindowDestroyed 1
    in isNothing (pairBurst ss 42 [created, destroyed])
       && isNothing (pairBurst ss 42 [destroyed, created])
       && replaceWindowIdentity old sibling ss == ss

-- Events not belonging to the pairing are handed back, untouched
prop_pairBurst_keeps_unrelated_events :: TestStackSet -> Property
prop_pairBurst_keeps_unrelated_events ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            unrelated = WindowCreated (mkWindowInfo (newId + 1) (pid + 1))
        in case pairBurst ss pid [created, unrelated, destroyed] of
            Just (_, _, [WindowCreated wi]) -> wiPid wi == pid + 1
            _ -> False

-- A focused window is routed to a hidden workspace exactly when it lives on one
prop_onHiddenWorkspace_matches_hidden_stacks :: TestStackSet -> WindowRef -> Bool
prop_onHiddenWorkspace_matches_hidden_stacks ss w =
    onHiddenWorkspace ss w == (w `elem` concatMap (W.integrate' . W.stack) (W.hidden ss))

-- No guard armed: never suppress
prop_shouldSuppressFrontApp_unarmed :: Bool
prop_shouldSuppressFrontApp_unarmed =
    not (shouldSuppressFrontApp originBase Nothing)

-- Still within the deadline (including exactly at it): suppress
prop_shouldSuppressFrontApp_within_deadline :: NonNegative Int -> Property
prop_shouldSuppressFrontApp_within_deadline (NonNegative ms) =
    let deadline = armKillChurnSuppression originBase
        graceMs = round (1000 * diffUTCTime deadline originBase) :: Int
    in ms <= graceMs ==>
        shouldSuppressFrontApp (addUTCTime (fromIntegral ms / 1000) originBase) (Just deadline)

-- Past the deadline: never suppress, however long ago it was armed
prop_shouldSuppressFrontApp_after_deadline :: Positive Int -> Bool
prop_shouldSuppressFrontApp_after_deadline (Positive extraMs) =
    let deadline = armKillChurnSuppression originBase
        graceSpan = diffUTCTime deadline originBase
        extra = fromIntegral extraMs / 1000
    in not (shouldSuppressFrontApp (addUTCTime (graceSpan + extra) originBase) (Just deadline))

-- Same deadline logic, armed for the empty-workspace guard instead: still
-- within deadline suppresses, past it doesn't
prop_armEmptyWorkspaceGuard_within_deadline :: NonNegative Int -> Property
prop_armEmptyWorkspaceGuard_within_deadline (NonNegative ms) =
    let deadline = armEmptyWorkspaceGuard originBase
        graceMs = round (1000 * diffUTCTime deadline originBase) :: Int
    in ms <= graceMs ==>
        shouldSuppressFrontApp (addUTCTime (fromIntegral ms / 1000) originBase) (Just deadline)

prop_armEmptyWorkspaceGuard_after_deadline :: Positive Int -> Bool
prop_armEmptyWorkspaceGuard_after_deadline (Positive extraMs) =
    let deadline = armEmptyWorkspaceGuard originBase
        graceSpan = diffUTCTime deadline originBase
        extra = fromIntegral extraMs / 1000
    in not (shouldSuppressFrontApp (addUTCTime (graceSpan + extra) originBase) (Just deadline))

-- Brain-side attribution of ignored windows to the queried screen
prop_attributeIgnored_home_screen :: Bool
prop_attributeIgnored_home_screen =
    attributeIgnoredWindows ignored twoScreenSet rectA facts == [50]
        && attributeIgnoredWindows ignored twoScreenSet rectB facts == [51]
  where
    rectA = screenRect (W.screenDetail (W.current twoScreenSet))
    rectB = screenRect (W.screenDetail (head (W.visible twoScreenSet)))
    ignored = Set.fromList [WindowRef 50 1, WindowRef 51 1, WindowRef 52 1]
    facts =
        [ (50, 1, Rectangle 100 100 200 200)          -- on the first screen
        , (51, 1, Rectangle 3500 200 300 300)         -- on the second screen
        , (52, 1, Rectangle 9000 9000 400 300)        -- parked: overlaps no screen
        , (53, 1, Rectangle 100 100 200 200)          -- not ignored
        ]

-- The ignored-window fact survives its JSON form
prop_ignoredFact_parses_back :: Word32 -> Int32 -> ScreenDetail -> Bool
prop_ignoredFact_parses_back wid pid (SD r) =
    let json = "{\"windowId\":" ++ show wid ++ ",\"pid\":" ++ show pid
            ++ ",\"frame\":" ++ BL.unpack (Aeson.encode r) ++ "}"
    in (Aeson.decode (BL.pack json) >>= parseMaybe parseIgnoredFact) == Just (wid, pid, r)

-- The reply names the attributed ids under the echoed frame
prop_ignoredAttributionReply_wire :: [Word32] -> ScreenDetail -> Property
prop_ignoredAttributionReply_wire wids (SD r) =
    let json = BL.unpack (Aeson.encode (IgnoredAttributionReply r wids))
    in counterexample json $ property $
        "\"cmd\":\"ignored-attribution-reply\"" `L.isInfixOf` json
        && ("\"windowIds\":[" ++ L.intercalate "," (map show wids) ++ "]") `L.isInfixOf` json

-- Overlap area of two rectangles
prop_rectOverlapArea_symmetric :: ScreenDetail -> ScreenDetail -> Bool
prop_rectOverlapArea_symmetric (SD a) (SD b) = rectOverlapArea a b == rectOverlapArea b a

prop_rectOverlapArea_nonnegative :: ScreenDetail -> ScreenDetail -> Bool
prop_rectOverlapArea_nonnegative (SD a) (SD b) = rectOverlapArea a b >= 0

prop_rectOverlapArea_adjacent_is_zero :: ScreenDetail -> Bool
prop_rectOverlapArea_adjacent_is_zero (SD a) =
    rectOverlapArea a a { rect_x = rect_x a + rect_w a + 1 } == 0

-- The landing screen is the one with the greatest overlap with the frame
prop_screenAt_picks_max_overlap :: TestStackSet -> ScreenDetail -> Bool
prop_screenAt_picks_max_overlap ss (SD r) =
    let overlapWith scr = rectOverlapArea r (screenRect (W.screenDetail scr))
        best = overlapWith (screenAt r ss)
    in all (\scr -> overlapWith scr <= best) (W.current ss : W.visible ss)

-- A popup small enough for either screen should fit its destination even
-- when it started at the far edge of a larger or differently aligned one.
prop_nativeFrameOn :: Property
prop_nativeFrameOn = forAll displays $ \(source, dest) ->
    forAll (popup source) $ \r ->
        let ws = W.new 0 ["a","b"] [SD source, SD dest] :: TestStackSet
            moved = nativeFrameOn ws dest r
        in conjoin
            [ nativeFrameOn ws source r === r
            , nativeFrameOn ws dest moved === moved
            , (rect_w moved, rect_h moved) === (rect_w r, rect_h r)
            , rectOverlapArea moved dest === rect_w r * rect_h r ]
  where
    displays = do
        small <- elements [ Rectangle (-1200) 140 1200 800, Rectangle 1920 (-90) 1200 800
                          , Rectangle 160 (-800) 1200 800, Rectangle 600 1080 1200 800 ]
        let big = Rectangle 0 0 1920 1080
        elements [(big, small), (small, big)]
    popup screen = do
        w <- points 1200
        h <- points 800
        x <- chooseInt (0, round (rect_w screen - w))
        y <- chooseInt (0, round (rect_h screen - h))
        pure (Rectangle (rect_x screen + fromIntegral x) (rect_y screen + fromIntegral y) w h)
    points n = fromIntegral <$> chooseInt (50, n)

-- A window already on the screen a frame lands on is not reassigned. Only
-- screens that overlap no other screen are used, since physical displays
-- do not overlap.
prop_crossedScreenTag_same_screen_is_nothing :: TestStackSet -> Property
prop_crossedScreenTag_same_screen_is_nothing ss =
    not (null onVisible) ==>
    forAll (elements onVisible) $ \(w, scr) ->
        crossedScreenTag w (screenRect (W.screenDetail scr)) ss == Nothing
  where
    allScreens = W.current ss : W.visible ss
    onVisible =
        [ (w, scr) | scr <- allScreens
                   , let r = screenRect (W.screenDetail scr)
                   , rect_w r > 0, rect_h r > 0
                   , all (\o -> W.screen o == W.screen scr
                              || rectOverlapArea r (screenRect (W.screenDetail o)) == 0)
                         allScreens
                   , w <- W.integrate' (W.stack (W.workspace scr)) ]

-- A window that is not managed is never reassigned
prop_crossedScreenTag_nonmember_is_nothing :: TestStackSet -> WindowRef -> Property
prop_crossedScreenTag_nonmember_is_nothing ss w =
    not (W.member w ss) ==>
    forAll arbitrary $ \(SD r) -> crossedScreenTag w r ss == Nothing

-- Dropping a managed window onto the other screen reassigns it to that screen's tag
prop_crossedScreenTag_moves_to_other_screen :: Bool
prop_crossedScreenTag_moves_to_other_screen =
    let w = WindowRef 1 1
        ss = W.insertUp w twoScreenSet
        otherRect = screenRect (W.screenDetail (head (W.visible ss)))
        ownRect = screenRect (W.screenDetail (W.current ss))
    in crossedScreenTag w otherRect ss == Just "b"
       && crossedScreenTag w ownRect ss == Nothing

-- The saved affinity records only the workspaces currently on a screen
prop_visibleAffinities_visible_only :: TestStackSet -> Bool
prop_visibleAffinities_visible_only ss =
    Map.keysSet aff == Set.fromList visibleTags
  where
    aff = visibleAffinities ss
    visibleTags = map (W.tag . W.workspace) (W.current ss : W.visible ss)

prop_visibleAffinities_fixture :: Bool
prop_visibleAffinities_fixture =
    visibleAffinities twoScreenSet == Map.fromList [("a", S 0), ("b", S 1)]

-- Frame repair after a SetFrames readback
-- An exact match settles the window, however many attempts preceded it
prop_repairStep_exact_match_forgets :: ScreenDetail -> NonNegative Int -> Bool
prop_repairStep_exact_match_forgets (SD w) (NonNegative attempts) =
    repairStep w w attempts == RepairForget

-- A position mismatch is actively re-sent, the same as a size mismatch --
-- some apps refuse a cross-display position write outright, with no later
-- event ever correcting it on their own, so it can't be left to settle by
-- itself the way a size-only mismatch used to be
prop_repairStep_position_mismatch_resends :: ScreenDetail -> Bool
prop_repairStep_position_mismatch_resends (SD w) =
    repairStep w w { rect_x = rect_x w + 10 } 0 == RepairResend

-- A mismatch in either position or size is re-sent up to the attempt cap
-- per layout decision, then left alone
prop_repairStep_resends_until_cap :: ScreenDetail -> Bool
prop_repairStep_resends_until_cap (SD w) =
    let off = w { rect_w = rect_w w + 10 }
    in all (\n -> repairStep w off n == RepairResend) [0 .. maxRepairAttempts - 1]
        && repairStep w off maxRepairAttempts == RepairDone

allProperties :: [(String, Property)]
allProperties =
    [ ("affinity: pin falls back to primary", property prop_affinity_pin_falls_back_to_primary)
    , ("affinity: split deals last chunks to attached", property prop_affinity_split_deals_last_chunks_to_attached)
    , ("affinity: undeclared is primary", property prop_affinity_undeclared_is_primary)
    , ("affinity: splitChunks covers evenly", property prop_splitChunks_covers_evenly)
    , ("affinity: viewOn shows on target and focuses", property prop_viewOn_shows_on_target_and_focuses)
    , ("affinity: viewOn moves a workspace visible elsewhere", property prop_viewOn_moves_a_workspace_visible_elsewhere)
    , ("affinity: viewOn on its own screen only focuses", property prop_viewOn_on_its_own_screen_only_focuses)
    , ("affinity: placeForRoles fills role screens", property prop_placeForRoles_fills_role_screens)
    , ("affinity: placeForRoles prefers last shown", property prop_placeForRoles_prefers_last_shown)
    , ("affinity: placeForRoles idempotent", property prop_placeForRoles_idempotent)
    , ("affinity: unplug/replug round trip", property prop_affinity_unplug_replug_round_trip)
    , ("affinity: view then place refills the displaced screen", property prop_view_then_place_refills_displaced_screen)
    , ("affinity: place pulls back a stranded role-mate", property prop_place_pulls_back_stranded_role_mate)
    , ("affinity: focusing a hidden window lands on its role screen", property prop_focusByRole_hidden_lands_on_role_screen)
    , ("affinity: focusing a visible window moves no workspace", property prop_focusByRole_visible_moves_nothing)
    , ("affinity: confirmed focus beats a same-PID window", property prop_focusByRole_confirmed_window_beats_same_pid)
    , ("affinity: role names round trip", property prop_role_names_round_trip)
    , ("state extras: JSON round trip", property prop_extras_round_trip)
    , ("parking: retries are bounded, quiet ones answered", property prop_parkRetry_bounded)
    , ("native floats: only while floating or awaiting restore", property prop_stillNative)
    , ("workspace layouts survive restart independently", prop_workspace_layouts_survive_restart)
    , ("state extras: other version refused", property prop_extras_other_version_refused)
    , ("state extras: prune to the main state", property prop_extras_prune)
    , ("ocr-index wire format", property prop_ocr_index_wire)
    , ("event logs redact window and peer content", property prop_event_logs_redact_content)
    , ("decode errors redact payload and parser content", property prop_decode_error_redacts_content)
    , ("overlay screen wire carries isActive", property prop_overlayScreen_wire_is_active)
    , ("overlay ignored window wire carries identity", property prop_overlayIgnored_wire)
    , ("title-changed wire format", property prop_title_changed_wire)
    , ("focus-query-empty wire format", property prop_focus_query_empty_wire)
    , ("timer persistence + legacy snapshot", property prop_timer_persistence)
    , ("invariant",               property prop_invariant)
    , ("focusUp/focusDown",       property prop_focusUp_focusDown)
    , ("focusDown/focusUp",       property prop_focusDown_focusUp)
    , ("focusMaster idem",        property prop_focusMaster_idem)
    , ("focusUp invariant",       property prop_focusUp_invariant)
    , ("focusDown invariant",     property prop_focusDown_invariant)
    , ("focusMaster invariant",   property prop_focusMaster_invariant)
    , ("focusUp local",           property prop_focusUp_local)
    , ("focusDown local",         property prop_focusDown_local)
    , ("focus all left",          property prop_focus_all_l)
    , ("focus all right",         property prop_focus_all_r)
    , ("focusWindow works",       property prop_focusWindow_works)
    , ("focusWindow invariant",   property prop_focusWindow_invariant)
    , ("view current",            property prop_view_current)
    , ("view idem",               property prop_view_idem)
    , ("view reversible",         property prop_view_reversible)
    , ("view invariant",          property prop_view_invariant)
    , ("greedyView current",      property prop_greedyView_current)
    , ("greedyView invariant",    property prop_greedyView_invariant)
    , ("insertUp invariant",      property prop_insertUp_invariant)
    , ("insert/delete",           property prop_insert_delete)
    , ("delete invariant",        property prop_delete_invariant)
    , ("delete member",           property prop_delete_member)
    , ("insert member",           property prop_insert_member)
    , ("size insert",             property prop_size_insert)
    , ("insert local",            property prop_insert_local)
    , ("swapMaster invariant",    property prop_swapMaster_invariant)
    , ("swapUp invariant",        property prop_swapUp_invariant)
    , ("swapDown invariant",      property prop_swapDown_invariant)
    , ("swapMaster focus",        property prop_swapMaster_focus)
    , ("swapUp focus",            property prop_swapUp_focus)
    , ("swapDown focus",          property prop_swapDown_focus)
    , ("swapMaster idem",         property prop_swapMaster_idem)
    , ("swapMaster local",        property prop_swapMaster_local)
    , ("shift invariant",         property prop_shift_invariant)
    , ("shift reversible",        property prop_shift_reversible)
    , ("float invariant",         property prop_float_invariant)
    , ("float/sink",              property prop_float_sink)
    , ("member/peek",             property prop_member_peek)
    , ("allWindows member",       property prop_allWindows_member)
    , ("currentTag",              property prop_currentTag)
    , ("screens current",         property prop_screens_current)
    , ("mapLayout id",            property prop_mapLayout_id)
    -- Affinity
    , ("updateAffinities records visible", property prop_updateAffinities_records_visible)
    , ("updateAffinities preserves hidden", property prop_updateAffinities_preserves_hidden)
    , ("viewOnScreen invariant",  property prop_viewOnScreen_invariant)
    , ("viewOnScreen places workspace", property prop_viewOnScreen_places_workspace)
    -- Focus resolution (multi-window-per-app focus fix)
    , ("focusedWindow picks exact",                  property prop_focusedWindow_picks_exact)
    , ("focusedWindow hidden is no-op",              property prop_focusedWindow_off_workspace_is_no_op)
    , ("focusedWindow keeps displayed set",          property prop_focusedWindow_never_changes_displayed_set)
    , ("focusedWindow follows to other screen",      property prop_focusedWindow_follows_to_other_screen)
    , ("focusedWindow invariant",                    property prop_focusedWindow_invariant)
    , ("focusedWindow unknown is no-op",             property prop_focusedWindow_unknown_noop)
    , ("focusedWindow distinguishes shared-PID",     property prop_focusedWindow_distinguishes_shared_pid)
    , ("broken PID-only is indistinguishable",       property prop_brokenPidOnly_indistinguishable)
    , ("confirmed focus preserves exact identity",   property prop_confirmedFocusTarget_preserves_exact)
    , ("armingIntent arms with target",                property prop_armingIntent_arms_when_target)
    , ("armingIntent Nothing arms target-less",        property prop_armingIntent_nothing_arms_targetless)
    , ("target-less intent never confirms",            property prop_targetless_never_confirms)
    , ("isFocusIntentTarget recognises target",        property prop_isFocusIntentTarget_recognises_target)
    , ("isFocusIntentTarget distinguishes others",     property prop_isFocusIntentTarget_distinguishes)
    , ("isIntentTargetPid matches same pid",           property prop_isIntentTargetPid_matches_same_pid)
    , ("isIntentTargetPid distinguishes cross-app",    property prop_isIntentTargetPid_distinguishes_other_pid)
    , ("settling echo recognises laid-out window",     property prop_isSettlingEcho_recognises_laid_out)
    , ("settling echo covers whole set, not just target", property prop_isSettlingEcho_covers_whole_set)
    , ("settling echo rejects an outsider window",     property prop_isSettlingEcho_rejects_outsider)
    , ("settling pid-echo matches and rejects",        property prop_isSettlingPidEcho_matches_and_rejects)
    , ("settle window bounds echo suppression",        property prop_settle_window_bounds_suppression)
    , ("settle window covers the real macOS burst",    property prop_settle_window_covers_real_burst)
    -- Cross-restart identity matcher
    -- Persistence round-trip (WindowRef identity)
    , ("persistence: kept saved survives, stale dropped", property prop_persistence_round_trip)
    , ("persistence: live-not-saved becomes 'new'",       property prop_persistence_unmatched_are_new)
    , ("persistence: surviving windows stay on workspace",property prop_persistence_workspace_preserved)
    -- Floating-map hygiene (the mcmonad.state leak)
    , ("floating: restore prunes float-only entries",  property prop_floating_pruned_on_restore)
    , ("floating: save filters float-only entries",    property prop_floating_pruned_on_save)
    , ("floating: stale delete clears floating",       property prop_stale_delete_clears_floating)
    -- Lazy restore (the 2026-08-28 empty-enumeration wipe)
    , ("pending: partition is exact",                  property prop_pending_partition_is_exact)
    , ("pending: merge back is identity",              property prop_pending_merge_is_identity)
    , ("pending: return order is irrelevant",          property prop_pending_place_order_independent)
    , ("pending: placing a member is identity",        property prop_pending_place_member_is_identity)
    , ("pending: unknown workspace is refused",        property prop_pending_place_unknown_tag_refused)
    , ("pending: survives save/load",                  property prop_pending_survives_save_load)
    -- serialToWindowSet restoring per-screen workspace assignment
    , ("serialToWindowSet respects ssAffinity",       property prop_serialToWindowSet_respects_affinity_two_screens)
    , ("serialToWindowSet preserves current tag",     property prop_serialToWindowSet_preserves_current_tag)
    , ("serialToWindowSet no affinity falls back",    property prop_serialToWindowSet_no_affinity_falls_back)
    , ("serialToWindowSet keeps absent-screen workspace", property prop_serialToWindowSet_keeps_workspace_from_absent_screen)
    -- Park-corner detection on side-by-side displays
    , ("park: second-screen tile is not parked",      property prop_parkCorner_tiled_on_second_screen)
    , ("park: second-screen half tile is not parked", property prop_parkCorner_half_tile_on_second_screen)
    , ("park: first-screen corner is parked",         property prop_parkCorner_parked_on_first_screen)
    , ("park: second-screen corner is parked",        property prop_parkCorner_parked_on_second_screen)
    , ("raise: new tiles then every visible float",   property prop_raiseOrder)
    , ("park: un-park sweep is drift",                property prop_parkCorner_rejects_unpark_sweep)
    , ("park: off the left edge is parked",           property prop_parkCorner_parked_off_left_edge)
    , ("park: three screens in a row",                property prop_parkCorner_three_in_a_row)
    -- Display reconfiguration
    , ("rescreen: unchanged is identity",             property prop_reassignScreens_unchanged_is_identity)
    , ("rescreen: preserves screen assignment",       property prop_reassignScreens_preserves_assignment)
    , ("rescreen: invariant + no window lost",        property prop_reassignScreens_invariant)
    , ("rescreen: focused monitor unplugged",         property prop_reassignScreens_drop_focused_screen)
    , ("rescreen: broken version swapped displays",   property prop_reassignScreens_fixes_the_swap)
    -- Re-manage routing after a reconcile-sweep reclaim
    , ("origin: pid guess",                           property prop_chooseOrigin_pid)
    , ("origin: expired pid guess is none",           property prop_chooseOrigin_expired)
    , ("reclaim: exact window, while fresh",          property prop_freshReclaim_exact_and_fresh)
    , ("origin: dead tag is not resurrected",         property prop_chooseOrigin_rejects_dead_tag)
    , ("origin: nothing known means no opinion",      property prop_chooseOrigin_empty_is_nothing)
    , ("reclaim: prune respects cap",                 property prop_pruneReclaims_respects_cap)
    , ("reclaim: prune drops expired",                property prop_pruneReclaims_drops_expired)
    , ("reclaim: prune keeps fresh entries",          property prop_pruneReclaims_keeps_fresh)

    , ("Full layout places only the focused window",  property prop_fullLayout_places_only_focused)

    , ("placeManaged: origin route beats pinning hook", property prop_placeManaged_origin_beats_hook)
    , ("placeManaged: no origin defers to hook",        property prop_placeManaged_no_origin_is_hook)

    , ("parking: unchanged set parks only orphans",     property prop_windowsToPark_unchanged_parks_orphans)
    , ("parking: changed set parks leavers and orphans", property prop_windowsToPark_changed_parks_both)
    -- Destroy/create burst coalescing: in-place identity replace
    , ("replace identity: no-op when equal",          property prop_replaceWindowIdentity_noop_when_equal)
    , ("replace identity: no-op when absent",         property prop_replaceWindowIdentity_noop_when_absent)
    , ("replace identity: invariant",                 property prop_replaceWindowIdentity_invariant)
    , ("replace identity: swaps membership",          property prop_replaceWindowIdentity_swaps_membership)
    , ("replace identity: preserves window count",    property prop_replaceWindowIdentity_preserves_count)
    , ("replace identity: preserves stack position",  property prop_replaceWindowIdentity_preserves_position)
    , ("replace identity: rekeys floating entry",     property prop_replaceWindowIdentity_rekeys_floating)

    , ("burst: destroy/create pair in either order",  property prop_pairBurst_pairs_either_order)
    , ("burst: pairing needs both halves",            property prop_pairBurst_needs_both_halves)
    , ("burst: a repeated create cannot duplicate a sibling", property prop_pairBurst_keeps_live_sibling)
    , ("burst: unrelated events are kept",            property prop_pairBurst_keeps_unrelated_events)

    , ("overlap area is symmetric",                   property prop_rectOverlapArea_symmetric)
    , ("overlap area is non-negative",                property prop_rectOverlapArea_nonnegative)
    , ("overlap area of adjacent rects is zero",      property prop_rectOverlapArea_adjacent_is_zero)
    , ("screenAt picks the greatest overlap",         property prop_screenAt_picks_max_overlap)
    , ("native float moves once and keeps its size", prop_nativeFrameOn)
    , ("crossed: same screen is no reassignment",     property prop_crossedScreenTag_same_screen_is_nothing)
    , ("crossed: unmanaged window is no reassignment", property prop_crossedScreenTag_nonmember_is_nothing)
    , ("crossed: drop on other screen reassigns",     property prop_crossedScreenTag_moves_to_other_screen)

    , ("saved affinity: visible workspaces only",     property prop_visibleAffinities_visible_only)
    , ("saved affinity: two-screen fixture",          property prop_visibleAffinities_fixture)

    , ("focus: hidden-workspace window is routed",    property prop_onHiddenWorkspace_matches_hidden_stacks)
    , ("focus: kill-churn suppression unarmed never suppresses", property prop_shouldSuppressFrontApp_unarmed)
    , ("focus: kill-churn suppression holds within deadline",    property prop_shouldSuppressFrontApp_within_deadline)
    , ("focus: kill-churn suppression lapses after deadline",    property prop_shouldSuppressFrontApp_after_deadline)
    , ("focus: empty-workspace guard holds within deadline",     property prop_armEmptyWorkspaceGuard_within_deadline)
    , ("focus: empty-workspace guard lapses after deadline",     property prop_armEmptyWorkspaceGuard_after_deadline)

    , ("ignored: attributed to nearest screen, parked excluded", property prop_attributeIgnored_home_screen)
    , ("ignored: fact JSON parses back",              property prop_ignoredFact_parses_back)
    , ("ignored: attribution reply wire format",      property prop_ignoredAttributionReply_wire)

    , ("repair: exact match settles",                 property prop_repairStep_exact_match_forgets)
    , ("repair: position mismatch is re-sent",        property prop_repairStep_position_mismatch_resends)
    , ("repair: frame re-sent until the attempt cap",   property prop_repairStep_resends_until_cap)
    ]
