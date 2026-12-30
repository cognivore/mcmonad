module Properties.Displays (properties) where

import qualified Data.List as L
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import MCMonad.Affinity
import MCMonad.Core (WindowRef(..), ScreenId(..), ScreenDetail, updateAffinities, visibleAffinities)
import MCMonad.Operations (reassignScreens)
import MCMonad.Sway (viewOnScreen)
import Properties.Fixtures
import Test.QuickCheck
import qualified XMonad.StackSet as W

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
        focusedElsewhere = any ((< W.screen (W.current ss)) . fst) details
    in focusedElsewhere ==> conjoin
        [ counterexample "old code should have swapped the assignment"
            $ fmap screenAssignment (reassignScreensBroken details ss)
                =/= Just (screenAssignment ss)
        , counterexample "new code must preserve the assignment"
            $ fmap screenAssignment (reassignScreens details ss)
                === Just (screenAssignment ss)
        ]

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

rolesPST :: Map.Map ScreenId ScreenRole
rolesPST = Map.fromList [(S 0, Primary), (S 1, Secondary), (S 2, Tertiary)]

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
        placed = f fixture3
    in f placed == placed

-- a lives on the tertiary screen; unplug it and a is hidden and views on
-- the primary; plug it back and a returns to it.
prop_affinity_unplug_replug_round_trip :: Bool
prop_affinity_unplug_replug_round_trip =
    let lastOn  = Map.fromList [(Tertiary, "a")]
        start   = placeForRoles affinityRules' rolesPST lastOn tags9 fixture3
        rolesPS = Map.fromList [(S 0, Primary), (S 1, Secondary)]
        roundTrip = do
            afterUnplug <- reassignScreens (take 2 threeScreens) start
            let gone = placeForRoles affinityRules' rolesPS lastOn tags9 afterUnplug
            afterReplug <- reassignScreens threeScreens gone
            let back = placeForRoles affinityRules' rolesPST lastOn tags9 afterReplug
            pure $ W.lookupWorkspace (S 2) start == Just "a"
                && "a" `elem` map W.tag (W.hidden gone)
                && W.lookupWorkspace (S 0) (viewOn (S 0) "a" gone) == Just "a"
                && W.lookupWorkspace (S 2) back == Just "a"
                && invariant back
    in roundTrip == Just True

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

prop_role_names_round_trip :: Bool
prop_role_names_round_trip =
    all (\r -> parseRole (roleName r) == Just r) [minBound .. maxBound]
    && parseRole "left" == Nothing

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

properties :: [(String, Property)]
properties =
    [ ("updateAffinities records visible", forAll genStackSet prop_updateAffinities_records_visible)
    , ("updateAffinities preserves hidden", forAll genStackSet prop_updateAffinities_preserves_hidden)
    , ("viewOnScreen invariant", forAll genStackSet prop_viewOnScreen_invariant)
    , ("viewOnScreen places workspace", forAll genStackSet prop_viewOnScreen_places_workspace)
    , ("rescreen: unchanged is identity",
       forAll genStackSet prop_reassignScreens_unchanged_is_identity)
    , ("rescreen: preserves screen assignment",
       forAll genStackSet prop_reassignScreens_preserves_assignment)
    , ("rescreen: invariant + no window lost", forAll genStackSet prop_reassignScreens_invariant)
    , ("rescreen: focused monitor unplugged",
       forAll genStackSet prop_reassignScreens_drop_focused_screen)
    , ("rescreen: broken version swapped displays",
       forAll genStackSet prop_reassignScreens_fixes_the_swap)
    , ("affinity: pin falls back to primary", property prop_affinity_pin_falls_back_to_primary)
    , ("affinity: split deals last chunks to attached",
       property prop_affinity_split_deals_last_chunks_to_attached)
    , ("affinity: undeclared is primary", property prop_affinity_undeclared_is_primary)
    , ("affinity: splitChunks covers evenly", property prop_splitChunks_covers_evenly)
    , ("affinity: viewOn shows on target and focuses",
       property prop_viewOn_shows_on_target_and_focuses)
    , ("affinity: viewOn moves a workspace visible elsewhere",
       property prop_viewOn_moves_a_workspace_visible_elsewhere)
    , ("affinity: viewOn on its own screen only focuses",
       property prop_viewOn_on_its_own_screen_only_focuses)
    , ("affinity: placeForRoles fills role screens", property prop_placeForRoles_fills_role_screens)
    , ("affinity: placeForRoles prefers last shown", property prop_placeForRoles_prefers_last_shown)
    , ("affinity: placeForRoles idempotent", property prop_placeForRoles_idempotent)
    , ("affinity: unplug/replug round trip", property prop_affinity_unplug_replug_round_trip)
    , ("affinity: view then place refills the displaced screen",
       property prop_view_then_place_refills_displaced_screen)
    , ("affinity: place pulls back a stranded role-mate",
       property prop_place_pulls_back_stranded_role_mate)
    , ("affinity: focusing a hidden window lands on its role screen",
       prop_focusByRole_hidden_lands_on_role_screen)
    , ("affinity: focusing a visible window moves no workspace",
       property prop_focusByRole_visible_moves_nothing)
    , ("affinity: confirmed focus beats a same-PID window",
       property prop_focusByRole_confirmed_window_beats_same_pid)
    , ("affinity: role names round trip", property prop_role_names_round_trip)
    , ("saved affinity: visible workspaces only",
       forAll genStackSet prop_visibleAffinities_visible_only)
    , ("saved affinity: two-screen fixture", property prop_visibleAffinities_fixture)
    ]
