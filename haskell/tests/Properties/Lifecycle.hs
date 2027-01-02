module Properties.Lifecycle (properties) where

import Data.Int (Int32)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing)
import qualified Data.Text as Text
import Data.Time.Clock (UTCTime, addUTCTime, diffUTCTime)
import qualified MCMonad.Control as Control
import MCMonad.Core (WindowRef(..))
import MCMonad.IPC (Event(..), WindowInfo(..))
import MCMonad.Main (pairBurst)
import MCMonad.Operations
    ( chooseOriginTag, unmanagedOriginTTL, freshReclaim, pruneReclaims
    , reclaimOriginTTL, reclaimOriginCap, placeManaged, replaceWindowIdentity
    )
import Properties.Fixtures
import Test.QuickCheck
import qualified XMonad.StackSet as W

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

prop_future_history :: Int32 -> Property
prop_future_history pid =
    let future = Map.singleton pid (aged "chat" (-1))
    in conjoin
        [ chooseOriginTag originBase liveTags pid future === Nothing
        , freshReclaim originBase pid future === Nothing
        , pruneReclaims originBase future === Map.empty
        ]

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

forReclaims :: ([(WindowRef, Int)] -> Property) -> Property
forReclaims = forAllShrink (listOf ((,) <$> genWindow <*> arbitrary)) (shrinkList shrinkAge)
  where
    shrinkAge (w, age) = [(w, younger) | younger <- shrink age]

mkReclaims :: [(WindowRef, Int)] -> Map.Map WindowRef (String, UTCTime)
mkReclaims entries =
    Map.fromList [ (w, aged "1" (abs age)) | (w, age) <- entries ]

-- 'reclaimOrigin' is fed by *every* unmanage, so pruning must actually
-- bound it — a fullscreen Space transition can churn the whole desktop.
prop_pruneReclaims_respects_cap :: [(WindowRef, Int)] -> Property
prop_pruneReclaims_respects_cap entries =
    let kept = Map.size . pruneReclaims originBase . mkReclaims
        -- The default list size is below the cap. Give every run a fresh,
        -- over-cap burst with distinct numbers as well as the arbitrary list.
        burst = [(WindowRef (fromIntegral n) 1, 0) | n <- [1 .. reclaimOriginCap + 1]]
    in conjoin [property (kept entries <= reclaimOriginCap), kept burst === reclaimOriginCap]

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

-- Same-pid destroy/create bursts: one of each pairs, in either arrival order
prop_pairBurst_pairs_either_order :: TestStackSet -> Property
prop_pairBurst_pairs_either_order ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            created = WindowCreated (mkWindowInfo newId pid)
            reopened = WindowCreated (mkWindowInfo (wrWindowId old) pid)
            destroyed = WindowDestroyed (wrWindowId old)
            summary = fmap (\(o, wi, rest) -> (o, wiWindowId wi, null rest))
        in conjoin
            [ summary (pairBurst ss pid [created, destroyed]) === Just (old, newId, True)
            , summary (pairBurst ss pid [destroyed, created]) === Just (old, newId, True)
            , summary (pairBurst ss pid [destroyed, reopened]) === Just (old, wrWindowId old, True)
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
            , isNothing (pairBurst ss pid [created, destroyed, UserMouseDown, other])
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

-- Only inert messages may come between the halves. A later action does
-- not veto the swap, and the remaining events keep their original order.
prop_pairBurst_preserves_order :: TestStackSet -> Property
prop_pairBurst_preserves_order ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            unrelated = WindowCreated (mkWindowInfo (newId + 1) (pid + 1))
            noise = [Ready, QueryScreensResponse [], QueryWindowsResponse [], IgnoredEvent mempty]
            ordered = [UserMouseDown, HotkeyPressed 1, MenuViewWorkspace "2", unrelated,
                       WorkspaceRequest mempty 0 [] (Control.parseRequest ["v1","status"]),
                       FrontAppChanged pid, FocusedWindowQueryResponse 1 newId pid,
                       FocusedWindowChanged newId pid, FocusedWindowQueryEmpty 1, ScreensChanged [],
                       WindowDragCompleted newId pid leftFrame, WindowFrameChanged newId leftFrame,
                       WindowTitleChanged newId pid Nothing, WindowFrameDefied newId pid leftFrame rightFrame]
            retained burst = case pairBurst ss pid burst of
                Just (_, _, [Ready, QueryScreensResponse [], QueryWindowsResponse [],
                             IgnoredEvent _, UserMouseDown, WindowCreated wi]) -> wiPid wi == pid + 1
                _ -> False
            check first second = conjoin $
                counterexample "The replacement lost or reordered later events"
                    (retained (first : noise ++ [second, UserMouseDown, unrelated])) :
                [counterexample ("Replacement crossed " ++ show boundary) $
                     isNothing (pairBurst ss pid [first, Ready, boundary, second])
                | boundary <- ordered]
        in conjoin [check created destroyed, check destroyed created]

-- Leading, intervening and trailing inert or other-owner events stay in
-- exact stream order. Other reports about this process stay after the swap.
prop_pairBurst_interleaved_stream :: TestStackSet -> Property
prop_pairBurst_interleaved_stream ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            otherId = newId + 1
            unknownId = newId + 2
            otherWin = WindowRef otherId (pid + 1)
            ss' = W.insertUp otherWin ss
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            pre = [Ready, IgnoredEvent (Text.pack "pre")]
            mid = [QueryWindowsResponse [], IgnoredEvent (Text.pack "mid")]
            post = [ QueryScreensResponse []
                   , IgnoredEvent (Text.pack "post")
                   , WindowDestroyed unknownId
                   , WindowDestroyed otherId
                   , WindowTitleChanged newId pid (Just (Text.pack "renamed"))
                   , WindowFrameChanged newId leftFrame
                   , WindowCreated (mkWindowInfo (newId + 3) (pid + 1))
                   ]
            expected = pre ++ mid ++ post
            summary = fmap (\(o, wi, rest) -> (o, wiWindowId wi, map show rest))
            check first second =
                summary (pairBurst ss' pid (pre ++ [first] ++ mid ++ [second] ++ post))
                    === Just (old, newId, map show expected)
        in freshWindow otherWin ss ==> conjoin [check created destroyed, check destroyed created]

-- Trailing same-pid lifecycle events veto even behind inert/other events,
-- and cross-pid or live-id collisions never collapse.
prop_pairBurst_trailing_and_owner_guards :: TestStackSet -> Property
prop_pairBurst_trailing_and_owner_guards ss =
    not (null (W.allWindows ss)) ==>
    forAll (elements (W.allWindows ss)) $ \old ->
        let pid = wrPid old
            newId = wrWindowId old + 100000
            sibId = newId + 1
            otherId = newId + 2
            unknownId = newId + 3
            sib = WindowRef sibId pid
            otherOwner = WindowRef otherId (pid + 1)
            ss' = W.insertUp otherOwner (W.insertUp sib ss)
            created = WindowCreated (mkWindowInfo newId pid)
            destroyed = WindowDestroyed (wrWindowId old)
            check first second = conjoin
                [ isNothing (pairBurst ss' pid [first, Ready, second, UserMouseDown, destroyed])
                , isNothing (pairBurst ss' pid [first, Ready, second, QueryScreensResponse [], WindowDestroyed sibId])
                , isNothing (pairBurst ss' pid [first, second, IgnoredEvent (Text.pack "post"), WindowCreated (mkWindowInfo (newId + 4) pid)])
                ]
            crossPid = WindowCreated (mkWindowInfo newId (pid + 1))
            liveOther = WindowCreated (mkWindowInfo otherId pid)
            unknownDestroy = WindowDestroyed unknownId
            pairRejected p a b = conjoin
                [ isNothing (pairBurst ss' p [a, b])
                , isNothing (pairBurst ss' p [b, a])
                ]
        in (freshWindow sib ss && freshWindow otherOwner ss) ==> conjoin
            [ check created destroyed
            , check destroyed created
            , pairRejected pid destroyed crossPid
            , pairRejected (pid + 1) destroyed crossPid
            , pairRejected pid destroyed liveOther
            , pairRejected pid unknownDestroy created
            ]

-- Duplicate WindowServer IDs in an unchecked StackSet resolve left-biased
-- both when matching the closing half and when scanning trailing destroys.
prop_pairBurst_left_biased_window_id :: Property
prop_pairBurst_left_biased_window_id =
    let w10a = WindowRef 10 42
        w10b = WindowRef 10 99
        w30  = WindowRef 30 42
        w31  = WindowRef 31 99
        ss   = W.insertUp w10a $ W.insertUp w30 $ W.view "1"
             $ W.insertUp w10b $ W.insertUp w31 $ W.view "2" fixture3
        summary = fmap (\(o, wi, rest) -> (o, wiWindowId wi, map show rest))
        c20a = WindowCreated (mkWindowInfo 20 42)
        c20b = WindowCreated (mkWindowInfo 20 99)
        c40a = WindowCreated (mkWindowInfo 40 42)
        c41b = WindowCreated (mkWindowInfo 41 99)
    in conjoin
        [ summary (pairBurst ss 42 [WindowDestroyed 10, c20a]) === Just (w10a, 20, [])
        , summary (pairBurst ss 42 [c20a, WindowDestroyed 10]) === Just (w10a, 20, [])
        , property $ isNothing (pairBurst ss 99 [WindowDestroyed 10, c20b])
        , property $ isNothing (pairBurst ss 99 [c20b, WindowDestroyed 10])
        , summary (pairBurst ss 99 [WindowDestroyed 31, c41b, WindowDestroyed 10])
              === Just (w31, 41, [show (WindowDestroyed 10)])
        , property $ isNothing (pairBurst ss 42 [WindowDestroyed 30, c40a, WindowDestroyed 10])
        ]

properties :: [(String, Property)]
properties =
    [ ("origin: pid guess", property prop_chooseOrigin_pid)
    , ("origin: expired pid guess is none", property prop_chooseOrigin_expired)
    , ("origin: a clock rollback invalidates old evidence", property prop_future_history)
    , ("origin: dead tag is not resurrected", property prop_chooseOrigin_rejects_dead_tag)
    , ("origin: nothing known means no opinion", property prop_chooseOrigin_empty_is_nothing)
    , ("reclaim: exact window, while fresh",
       forAll genWindow $ \a -> forAll genWindow (prop_freshReclaim_exact_and_fresh a))
    , ("reclaim: prune respects cap", forReclaims prop_pruneReclaims_respects_cap)
    , ("reclaim: prune drops expired", forReclaims prop_pruneReclaims_drops_expired)
    , ("reclaim: prune keeps fresh entries", forWindows prop_pruneReclaims_keeps_fresh)
    , ("replace identity: no-op when equal",
       forWindowAndStack prop_replaceWindowIdentity_noop_when_equal)
    , ("replace identity: no-op when absent",
       forAll genWindow $ \w -> forWindowAndStack (prop_replaceWindowIdentity_noop_when_absent w))
    , ("replace identity: invariant", forWindowAndStack prop_replaceWindowIdentity_invariant)
    , ("replace identity: swaps membership",
       forWindowAndStack prop_replaceWindowIdentity_swaps_membership)
    , ("replace identity: preserves window count",
       forWindowAndStack prop_replaceWindowIdentity_preserves_count)
    , ("replace identity: preserves stack position",
       forWindowAndStack prop_replaceWindowIdentity_preserves_position)
    , ("replace identity: rekeys floating entry",
       forWindowAndStack prop_replaceWindowIdentity_rekeys_floating)
    , ("placeManaged: origin route beats pinning hook",
       forWindowAndStack (flip prop_placeManaged_origin_beats_hook))
    , ("placeManaged: no origin defers to hook",
       forWindowAndStack (flip prop_placeManaged_no_origin_is_hook))
    , ("burst: destroy/create pair in either order",
       forAll genStackSet prop_pairBurst_pairs_either_order)
    , ("burst: pairing needs both halves", forAll genStackSet prop_pairBurst_needs_both_halves)
    , ("burst: a repeated create cannot duplicate a sibling",
       property prop_pairBurst_keeps_live_sibling)
    , ("burst: preserve event order across user actions", forAll genStackSet prop_pairBurst_preserves_order)
    , ("burst: interleaved leading, middle and trailing events keep exact order",
       forAll genStackSet prop_pairBurst_interleaved_stream)
    , ("burst: trailing same-pid events veto and owner guards hold",
       forAll genStackSet prop_pairBurst_trailing_and_owner_guards)
    , ("burst: duplicate window IDs resolve left-biased", prop_pairBurst_left_biased_window_id)
    ]
