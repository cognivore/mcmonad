module Properties.Focus (properties) where

import Data.Int (Int32)
import qualified Data.List as L
import Data.Maybe (isNothing)
import qualified Data.Set as Set
import Data.Time.Clock (addUTCTime, diffUTCTime)
import MCMonad.Core
    ( WindowRef(..), resolveFocusedWindow, FocusIntent(..), armingIntent
    , isFocusIntentTarget, isIntentTargetPid, isSettlingEcho, isSettlingPidEcho
    , withinSettleWindow, armKillChurnSuppression, armEmptyWorkspaceGuard
    , shouldSuppressFrontApp
    )
import MCMonad.Main (onHiddenWorkspace, confirmedFocusTarget)
import Properties.Fixtures
import Test.QuickCheck
import qualified XMonad.StackSet as W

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
        baseSS <- genStackSet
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

-- A direct focus notification cannot switch to a hidden workspace.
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
    outsider /= target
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

-- A focused window is routed to a hidden workspace exactly when it lives on one
prop_onHiddenWorkspace_matches_hidden_stacks :: TestStackSet -> WindowRef -> Bool
prop_onHiddenWorkspace_matches_hidden_stacks ss w =
    let hidden = Set.fromList (hiddenWindowsForTest ss)
        agrees candidate = onHiddenWorkspace ss candidate == Set.member candidate hidden
    in all agrees (w : W.allWindows ss)

-- No guard armed: never suppress
prop_shouldSuppressFrontApp_unarmed :: Bool
prop_shouldSuppressFrontApp_unarmed =
    not (shouldSuppressFrontApp originBase Nothing)

-- Still within the deadline (including exactly at it): suppress
prop_shouldSuppressFrontApp_within_deadline :: NonNegative Int -> Property
prop_shouldSuppressFrontApp_within_deadline (NonNegative ms) =
    let deadline = armKillChurnSuppression originBase
        graceMs = round (1000 * diffUTCTime deadline originBase) :: Int
    in ms <= graceMs ==> conjoin
        [ property (shouldSuppressFrontApp deadline (Just deadline))
        , property (shouldSuppressFrontApp (addUTCTime (fromIntegral ms / 1000) originBase) (Just deadline))
        ]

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
    in ms <= graceMs ==> conjoin
        [ property (shouldSuppressFrontApp deadline (Just deadline))
        , property (shouldSuppressFrontApp (addUTCTime (fromIntegral ms / 1000) originBase) (Just deadline))
        ]

prop_armEmptyWorkspaceGuard_after_deadline :: Positive Int -> Bool
prop_armEmptyWorkspaceGuard_after_deadline (Positive extraMs) =
    let deadline = armEmptyWorkspaceGuard originBase
        graceSpan = diffUTCTime deadline originBase
        extra = fromIntegral extraMs / 1000
    in not (shouldSuppressFrontApp (addUTCTime (graceSpan + extra) originBase) (Just deadline))

properties :: [(String, Property)]
properties =
    [ ("focusedWindow picks exact", forAll genStackSet prop_focusedWindow_picks_exact)
    , ("focusedWindow hidden is no-op", forAll genStackSet prop_focusedWindow_off_workspace_is_no_op)
    , ("focusedWindow keeps displayed set",
       forAll genStackSet prop_focusedWindow_never_changes_displayed_set)
    , ("focusedWindow follows to other screen",
       forAll genStackSet prop_focusedWindow_follows_to_other_screen)
    , ("focusedWindow invariant", forAll genStackSet prop_focusedWindow_invariant)
    , ("focusedWindow unknown is no-op", forAll genStackSet prop_focusedWindow_unknown_noop)
    , ("focusedWindow distinguishes shared-PID", property prop_focusedWindow_distinguishes_shared_pid)
    , ("broken PID-only is indistinguishable", property prop_brokenPidOnly_indistinguishable)
    , ("confirmed focus preserves exact identity", property prop_confirmedFocusTarget_preserves_exact)
    , ("armingIntent arms with target", forAll genWindow prop_armingIntent_arms_when_target)
    , ("armingIntent Nothing arms target-less", forWindows prop_armingIntent_nothing_arms_targetless)
    , ("target-less intent never confirms", forAll genWindow prop_targetless_never_confirms)
    , ("isFocusIntentTarget recognises target",
       forAll genWindow prop_isFocusIntentTarget_recognises_target)
    , ("isFocusIntentTarget distinguishes others",
       forAll genWindow $ \a -> forAll genWindow (prop_isFocusIntentTarget_distinguishes a))
    , ("isIntentTargetPid matches same pid", property prop_isIntentTargetPid_matches_same_pid)
    , ("isIntentTargetPid distinguishes cross-app",
       property prop_isIntentTargetPid_distinguishes_other_pid)
    , ("settling echo recognises laid-out window",
       forAll genWindow $ \w -> forWindows (prop_isSettlingEcho_recognises_laid_out w))
    , ("settling echo covers whole set, not just target",
       forAll genWindow $ \a -> forAll genWindow (prop_isSettlingEcho_covers_whole_set a))
    , ("settling echo rejects an outsider window",
       forAll genWindow $ \a -> forAll genWindow (prop_isSettlingEcho_rejects_outsider a))
    , ("settling pid-echo matches and rejects",
       forAll genWindow prop_isSettlingPidEcho_matches_and_rejects)
    , ("settle window bounds echo suppression", forAll genWindow prop_settle_window_bounds_suppression)
    , ("settle window covers the real macOS burst",
       forAll genWindow prop_settle_window_covers_real_burst)
    , ("focus: hidden-workspace window is routed",
       forWindowAndStack (flip prop_onHiddenWorkspace_matches_hidden_stacks))
    , ("focus: kill-churn suppression unarmed never suppresses",
       property prop_shouldSuppressFrontApp_unarmed)
    , ("focus: kill-churn suppression holds within deadline",
       property prop_shouldSuppressFrontApp_within_deadline)
    , ("focus: kill-churn suppression lapses after deadline",
       property prop_shouldSuppressFrontApp_after_deadline)
    , ("focus: empty-workspace guard holds within deadline",
       property prop_armEmptyWorkspaceGuard_within_deadline)
    , ("focus: empty-workspace guard lapses after deadline",
       property prop_armEmptyWorkspaceGuard_after_deadline)
    ]
