{-# LANGUAGE OverloadedStrings #-}
module Properties.Persistence (properties) where

import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.List as L
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import qualified Data.Text as Text
import MCMonad.Core
    ( WindowRef(..), ScreenId(..), ScreenDetail(..), Rectangle(..)
    , PendingWindow(..), Timer(..), Layout(..) )
import MCMonad.IPC (WindowInfo(..))
import MCMonad.Layout (Full(..), Tall(..), Mirror(..), Choose(..), CL(..))
import MCMonad.Persistence
    ( SerialState(..), SerStack(..), persistenceVersion, serialToWindowSet
    , windowSetToSerial, partitionPending, placementOf, placePending, mergePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras
    , SavedLayouts(..), snapshotLayouts, restoreLayouts
    )
import Properties.Fixtures
import Test.QuickCheck
import Text.Read (readMaybe)
import qualified XMonad.StackSet as W

-- Three windows share a process. The left workspace owns two and the
-- right owns one. The daemon can enumerate any subset plus new windows.
leftFocus, leftOther, rightFocus :: WindowRef
leftFocus = WindowRef 1 100
leftOther = WindowRef 2 100
rightFocus = WindowRef 3 100

savedRefs :: [WindowRef]
savedRefs = [leftFocus, leftOther, rightFocus]

savedState :: SerialState WindowRef
savedState = SerialState
    { ssVersion = persistenceVersion
    , ssStacks = [ ("L", Just (SerStack leftFocus [] [leftOther]))
                 , ("R", Just (SerStack rightFocus [] [])) ]
    , ssCurrentTag = "L"
    , ssFloating = []
    , ssAffinity = [("L", 0), ("R", 1)]
    , ssTimers = []
    , ssNextTimerId = 1
    }

genPersistCase :: Gen ([WindowRef], [WindowRef])
genPersistCase = do
    kept <- sublistOf savedRefs
    extras <- listOf (WindowRef <$> choose (100, 200) <*> pure 200)
    pure (kept, extras)

restored :: SerialState WindowRef -> TestStackSet
restored = serialToWindowSet 0 ["L", "R"] twoScreens

-- Match the daemon's exact number and owner through the same partition
-- used at startup. An absent window keeps its pending placement.
reconcile :: [WindowRef] -> (TestStackSet, Map.Map WindowRef (PendingWindow WindowRef))
reconcile live = partitionPending enumerated (restored savedState)
  where
    details = [mkWindowInfo (wrWindowId w) (wrPid w) | w <- live]
    enumerated = Set.fromList [WindowRef (wiWindowId wi) (wiPid wi) | wi <- details]

prop_persistence_round_trip :: Property
prop_persistence_round_trip = forAll genPersistCase $ \(kept, extras) ->
    let (ws, pending) = reconcile (kept ++ extras)
    in conjoin
        [ L.sort (W.allWindows ws) === L.sort kept
        , Map.keysSet pending === Set.fromList (savedRefs L.\\ kept)
        ]

prop_persistence_unmatched_are_new :: Property
prop_persistence_unmatched_are_new = forAll genPersistCase $ \(kept, extras) ->
    let lives = kept ++ extras
        (ws, _) = reconcile lives
    in filter (not . (`W.member` ws)) lives === extras

prop_persistence_workspace_preserved :: Property
prop_persistence_workspace_preserved = forAll genPersistCase $ \(kept, extras) ->
    let (ws, _) = reconcile (kept ++ extras)
        check w tag = W.findTag w ws === if w `elem` kept then Just tag else Nothing
    in conjoin [check leftFocus "L", check leftOther "L", check rightFocus "R"]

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
prop_floating_pruned_on_restore = forAll (elements savedRefs) $ \member ->
    let garbage = WindowRef 9999 9999
        saved = savedState
            { ssFloating = [ (member,    (0.1, 0.1, 0.5, 0.5))
                           , (garbage, (0.2, 0.2, 0.5, 0.5))
                           ]
            }
        ws = restored saved
    in counterexample ("floating=" ++ show (Map.keys (W.floating ws))) $
       Map.member member (W.floating ws)
       .&&. not (Map.member garbage (W.floating ws))

-- Saving keeps floating entries for members and never emits one for a
-- float-only (leaked) window.
prop_floating_pruned_on_save :: Property
prop_floating_pruned_on_save = forAll (elements savedRefs) $ \member ->
    let garbage = WindowRef 9999 9999
        ws0 = restored savedState
        ws  = ws0 { W.floating = Map.fromList
                        [ (member,    W.RationalRect 0.1 0.1 0.5 0.5)
                        , (garbage, W.RationalRect 0.2 0.2 0.5 0.5)
                        ]
                  }
        ser = windowSetToSerial ws Map.empty [] 1
        savedFloats = map fst (ssFloating ser)
    in counterexample ("ssFloating=" ++ show savedFloats) $
       (member `elem` savedFloats) .&&. (garbage `notElem` savedFloats)

-- The stale-window reconciliation at restore uses the full 'W.delete':
-- a floated stale window loses its floating entry along with its stack
-- slot.
prop_stale_delete_clears_floating :: Property
prop_stale_delete_clears_floating = forAll (elements savedRefs) $ \member ->
    let saved = savedState
            { ssFloating = [ (member, (0.1, 0.1, 0.5, 0.5)) ] }
        ws0 = restored saved
        -- Reconcile through the production operation when this float vanished.
        (ws, _) = partitionPending (Set.delete member (Set.fromList savedRefs)) ws0
    in counterexample ("floating=" ++ show (Map.keys (W.floating ws))) $
       not (W.member member ws)
       .&&. not (Map.member member (W.floating ws))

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

-- Surplus displays before a saved affinity stay unassigned without losing
-- the later display's workspace.
prop_serialToWindowSet_surplus_screens_keep_later_affinity :: Property
prop_serialToWindowSet_surplus_screens_keep_later_affinity =
    let saved = SerialState
            { ssVersion    = persistenceVersion
            , ssStacks     = [("solo", Just (SerStack leftFocus [] []))]
            , ssCurrentTag = "solo"
            , ssFloating   = []
            , ssAffinity   = [("solo", 2)]
            , ssTimers     = []
            , ssNextTimerId = 1
            }
        ws :: TestStackSet
        ws = serialToWindowSet 0 ["solo"] threeScreens saved
    in conjoin
        [ W.screen (W.current ws) === S 2
        , W.currentTag ws === "solo"
        , null (W.visible ws) === True
        , null (W.hidden ws) === True
        ]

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

-- | A StackSet (with a random floating subset) plus a random subset of its
-- windows playing "what the daemon enumerated"; everything else is pending.
genPendingCase :: Gen (TestStackSet, Set.Set WindowRef)
genPendingCase = do
    ws0 <- genStackSet
    let wins = W.allWindows ws0
        coord = (/ 10) . fromIntegral <$> choose (1, 9 :: Int)
        genRect = W.RationalRect <$> coord <*> coord <*> coord <*> coord
    floated <- sublistOf wins
    rects <- mapM (\w -> (w,) <$> genRect) floated
    let ws = ws0 { W.floating = Map.fromList rects }
    live <- sublistOf wins
    return (ws, Set.fromList live)

-- Record each placement independently of the bulk traversal. On surviving
-- windows StackSet deletion defines the focused neighbour and float set.
prop_saved_placements :: Property
prop_saved_placements = forAll genPendingCase $ \(ws, live) ->
    let (kept, pend) = partitionPending live ws
        rect (W.RationalRect x y width height) = (x, y, width, height)
        saved = Map.fromList
            [ (w, PendingWindow (W.tag wsp) (reverse (takeWhile (/= w) order))
                        (W.focus st == w) (rect <$> Map.lookup w (W.floating ws)))
            | wsp <- W.workspaces ws, Just st <- [W.stack wsp]
            , let order = W.integrate st, w <- order ]
        missing = filter (`Set.notMember` live) (W.allWindows ws)
    in conjoin
        [ kept === foldr W.delete ws missing
        , pend === Map.withoutKeys saved live
        , conjoin [ placementOf w ws === Just pw | (w, pw) <- Map.toList saved ]
        , placementOf (WindowRef 999999 999) ws === Nothing
        ]

prop_placement_stops_at_target :: Property
prop_placement_stops_at_target = once $
    let later = error "A single placement lookup read past the requested window."
        stack = SerStack leftFocus [leftOther] (rightFocus : later)
        ws = restored savedState { ssStacks = [("L", Just stack)] }
    in placementOf leftFocus ws === Just (PendingWindow "L" [leftOther] True Nothing)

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

-- Existing windows may have moved during a partial restore. A stale record
-- cannot reclaim one, add a float for a removed workspace, or use an owner
-- on a different workspace as the anchor. Two insertions after the same
-- anchor keep the inner chain together.
prop_pending_after_edits :: Property
prop_pending_after_edits = once $
    let w n = WindowRef n 100
        rect = (0,0,1/2,1/2)
        home i before focused = (w i, PendingWindow "L" before focused Nothing)
        returned = Map.fromList
            [ home 9 [leftOther,leftFocus] False
            , home 8 [w 9] False
            , home 7 [leftFocus] True
            , (w 6, PendingWindow "L" [w 8] False (Just rect))
            , home 5 [w 4] False
            , home 4 [w 5] False
            , (leftOther, PendingWindow "L" [w 5] True (Just rect))
            , (w 10, PendingWindow "gone" [] True (Just rect))
            ]
        edited = restored savedState { ssStacks =
            [ ("L", Just (SerStack rightFocus [leftFocus] []))
            , ("R", Just (SerStack leftOther [] [])) ] }
        expected = restored savedState
            { ssStacks = [ ("L", Just (SerStack (w 7) [leftFocus,w 4,w 5] [w 9,w 8,w 6,rightFocus]))
                         , ("R", Just (SerStack leftOther [] [])) ]
            , ssFloating = [(w 6, rect)] }
    in mergePending returned edited === expected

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
prop_timer_persistence timerLabel (Positive seconds) =
    let timer = Timer 42 timerLabel 1001 "work" (Just (fromIntegral seconds))
        legacy = "SerialState {ssVersion = 3, ssStacks = [(\"work\",Just (SerStack {ssFocus = 7, ssUp = [], ssDown = [8]}))], ssCurrentTag = \"work\", ssFloating = [], ssAffinity = [(\"work\",0)], ssTimers = [Timer {tmId = 42, tmLabel = \"check\", tmFireAt = 1001.0, tmWorkspace = \"work\"}], ssNextTimerId = 43}"
        expected = SerialState 3 [("work", Just (SerStack 7 [] [8]))]
                     "work" [] [("work", 0)] [Timer 42 "check" 1001 "work" Nothing] 43
    in conjoin
        [ readMaybe (show timer) === Just timer
        , (readMaybe legacy :: Maybe (SerialState Int)) === Just expected
        , readMaybe (show expected) === Just expected
        ]

-- The state kept beside the main file survives its JSON form.
prop_extras_round_trip :: [(String, NonNegative Int)] -> Property
prop_extras_round_trip learned =
    forAllShrink (listOf ((,) <$> genWindow <*> genScreenDetail)) (shrinkList (const [])) $ \natives ->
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
        badLayoutsJson = "{\"version\":1,\"learnedAffinity\":[],\"nativeFloats\":[],\"layouts\":123}"
        badNativeFrameJson = "{\"version\":1,\"learnedAffinity\":[],\"nativeFloats\":[{\"windowId\":1,\"pid\":2,\"frame\":{\"x\":0,\"y\":0,\"w\":-1,\"h\":10}}]}"
        mixedJson = "{\"version\":1,\"learnedAffinity\":[{\"tag\":\"b\",\"screen\":1}],\"nativeFloats\":[],\"layouts\":{\"default\":\"Full\",\"workspaces\":{\"n\":false,\"b\":\"Full\"}}}"
    in conjoin
        [ fmap (\e -> states (restoreLayouts def (seLayouts e) rebuilt))
               (decodeExtras (encodeExtras extras)) === Right (states changed)
        , states (restoreLayouts def (Just damaged) rebuilt) === Map.insert "n" (show def) (states changed)
        , states (restoreLayouts newDefault (Just saved) reconfigured) === states reconfigured
        , decodeExtras oldJson === Right noExtras
        , decodeExtras badLayoutsJson === Right noExtras
        , case decodeExtras badNativeFrameJson of
            Left reason -> counterexample reason ("nonnegative dimensions" `L.isInfixOf` reason)
            Right _ -> counterexample "accepted a negative native width" False
        , decodeExtras mixedJson === Right (StateExtras (Map.singleton "b" (S 1)) Map.empty
                                               (Just (SavedLayouts "Full" (Map.singleton "b" "Full"))))
        ]

properties :: [(String, Property)]
properties =
    [ ("persistence: kept saved survives, stale dropped", prop_persistence_round_trip)
    , ("persistence: live-not-saved becomes 'new'", prop_persistence_unmatched_are_new)
    , ("persistence: surviving windows stay on workspace", prop_persistence_workspace_preserved)
    , ("floating: restore prunes float-only entries", prop_floating_pruned_on_restore)
    , ("floating: save filters float-only entries", prop_floating_pruned_on_save)
    , ("floating: stale delete clears floating", prop_stale_delete_clears_floating)
    , ("serialToWindowSet respects ssAffinity",
       property prop_serialToWindowSet_respects_affinity_two_screens)
    , ("serialToWindowSet preserves current tag",
       property prop_serialToWindowSet_preserves_current_tag)
    , ("serialToWindowSet no affinity falls back", prop_serialToWindowSet_no_affinity_falls_back)
    , ("serialToWindowSet keeps absent-screen workspace",
       prop_serialToWindowSet_keeps_workspace_from_absent_screen)
    , ("serialToWindowSet surplus screens keep later affinity",
       prop_serialToWindowSet_surplus_screens_keep_later_affinity)
    , ("pending: partition is exact", prop_pending_partition_is_exact)
    , ("pending: order, focus and floating frames", prop_saved_placements)
    , ("pending: a single lookup stops at its target", prop_placement_stops_at_target)
    , ("pending: merge back is identity", prop_pending_merge_is_identity)
    , ("pending: return order is irrelevant", prop_pending_place_order_independent)
    , ("pending: placing a member is identity", prop_pending_place_member_is_identity)
    , ("pending: unknown workspace is refused", prop_pending_place_unknown_tag_refused)
    , ("pending: changed stacks and stale claims", prop_pending_after_edits)
    , ("pending: survives save/load", prop_pending_survives_save_load)
    , ("timer persistence + legacy snapshot", property prop_timer_persistence)
    , ("state extras: JSON round trip", property prop_extras_round_trip)
    , ("state extras: other version refused", property prop_extras_other_version_refused)
    , ("state extras: prune to the main state", property prop_extras_prune)
    , ("workspace layouts survive restart independently", prop_workspace_layouts_survive_restart)
    ]
