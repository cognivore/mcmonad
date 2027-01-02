module Properties.StackSet (properties) where

import Data.Maybe (isNothing, listToMaybe)
import MCMonad.Core
    ( WindowRef, ScreenDetail(..), LayoutClass(..)
    , Message, ChangeLayout, Resize, IncMasterN, fromMessage, someMessage )
import MCMonad.Layout (Full(..))
import Properties.Fixtures
import Test.QuickCheck
import qualified XMonad.Layout as XMonad (Resize(..), IncMasterN(..), ChangeLayout(..))
import qualified XMonad.StackSet as W

-- === STRUCTURAL INVARIANTS ===

prop_invariant :: TestStackSet -> Bool
prop_invariant = invariant

-- === FOCUS OPERATIONS ===

prop_focusUp_focusDown :: TestStackSet -> Bool
prop_focusUp_focusDown x = W.focusUp (W.focusDown x) == x

prop_focusDown_focusUp :: TestStackSet -> Bool
prop_focusDown_focusUp x = W.focusDown (W.focusUp x) == x

prop_focusMaster_idem :: TestStackSet -> Bool
prop_focusMaster_idem x =
    let focused = W.focusMaster x
    in W.focusMaster focused == focused && W.peek focused == listToMaybe (W.index x)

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
        let back = W.view t (W.view t' x)
        in W.currentTag back == t && W.peek back == W.peek x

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
prop_shift_reversible x = case (W.peek x, otherTags) of
    (Just w, _ : _) -> forAll (elements otherTags) $ \dest ->
        let shifted = W.shift dest x
            restored = W.shiftWin origin w shifted
        in conjoin
            [ W.findTag w shifted === Just dest
            , W.findTag w restored === Just origin
            , property (invariant shifted && invariant restored)
            ]
    _ -> property True
  where
    origin = W.currentTag x
    otherTags = filter (/= origin) (map W.tag (W.workspaces x))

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

-- Full layout: only the focused window gets a rect
prop_fullLayout_places_only_focused :: Property
prop_fullLayout_places_only_focused =
    forAll genWindow $ \focused ->
    forWindows $ \up ->
    forWindows $ \down ->
    forAll genScreenDetail $ \(SD r) ->
        pureLayout Full r (W.Stack focused up down) === [(focused, r)]

newtype CustomMessage = CustomMessage Int deriving (Eq, Show)
instance Message CustomMessage

-- Direct re-exports let configs declare Message instances and match xmonad messages.
prop_message_reexport_roundtrip :: Int -> Property
prop_message_reexport_roundtrip n = conjoin
    [ fromMessage (someMessage (CustomMessage n)) === Just (CustomMessage n)
    , isNothing (fromMessage (someMessage (CustomMessage n)) :: Maybe ChangeLayout) === True
    , case fromMessage (someMessage XMonad.NextLayout) :: Maybe ChangeLayout of
        Just XMonad.NextLayout -> property True
        _                      -> property False
    , case fromMessage (someMessage XMonad.Shrink) :: Maybe Resize of
        Just XMonad.Shrink -> property True
        _                  -> property False
    , case fromMessage (someMessage (XMonad.IncMasterN n)) :: Maybe IncMasterN of
        Just (XMonad.IncMasterN k) -> k === n
        Nothing                    -> property False
    ]

properties :: [(String, Property)]
properties =
    [ ("invariant", forAll genStackSet prop_invariant)
    , ("focusUp/focusDown", forAll genStackSet prop_focusUp_focusDown)
    , ("focusDown/focusUp", forAll genStackSet prop_focusDown_focusUp)
    , ("focusMaster idem", forAll genStackSet prop_focusMaster_idem)
    , ("focusUp invariant", forAll genStackSet prop_focusUp_invariant)
    , ("focusDown invariant", forAll genStackSet prop_focusDown_invariant)
    , ("focusMaster invariant", forAll genStackSet prop_focusMaster_invariant)
    , ("focusUp local", forAll genStackSet prop_focusUp_local)
    , ("focusDown local", forAll genStackSet prop_focusDown_local)
    , ("focus all left", forAll genStackSet prop_focus_all_l)
    , ("focus all right", forAll genStackSet prop_focus_all_r)
    , ("focusWindow works", forAll genStackSet prop_focusWindow_works)
    , ("focusWindow invariant", forAll genStackSet prop_focusWindow_invariant)
    , ("view current", forAll genStackSet prop_view_current)
    , ("view idem", forAll genStackSet prop_view_idem)
    , ("view reversible", forAll genStackSet prop_view_reversible)
    , ("view invariant", forAll genStackSet prop_view_invariant)
    , ("greedyView current", forAll genStackSet prop_greedyView_current)
    , ("greedyView invariant", forAll genStackSet prop_greedyView_invariant)
    , ("insertUp invariant", forWindowAndStack prop_insertUp_invariant)
    , ("insert/delete", forWindowAndStack prop_insert_delete)
    , ("delete invariant", forAll genStackSet prop_delete_invariant)
    , ("delete member", forAll genStackSet prop_delete_member)
    , ("insert member", forWindowAndStack prop_insert_member)
    , ("size insert", forWindowAndStack prop_size_insert)
    , ("insert local", forWindowAndStack prop_insert_local)
    , ("swapMaster invariant", forAll genStackSet prop_swapMaster_invariant)
    , ("swapUp invariant", forAll genStackSet prop_swapUp_invariant)
    , ("swapDown invariant", forAll genStackSet prop_swapDown_invariant)
    , ("swapMaster focus", forAll genStackSet prop_swapMaster_focus)
    , ("swapUp focus", forAll genStackSet prop_swapUp_focus)
    , ("swapDown focus", forAll genStackSet prop_swapDown_focus)
    , ("swapMaster idem", forAll genStackSet prop_swapMaster_idem)
    , ("swapMaster local", forAll genStackSet prop_swapMaster_local)
    , ("shift invariant", forAll genStackSet prop_shift_invariant)
    , ("shift reversible", forAll genStackSet prop_shift_reversible)
    , ("float invariant", forAll genStackSet prop_float_invariant)
    , ("float/sink", forAll genStackSet prop_float_sink)
    , ("member/peek", forAll genStackSet prop_member_peek)
    , ("allWindows member", forAll genStackSet prop_allWindows_member)
    , ("currentTag", forAll genStackSet prop_currentTag)
    , ("screens current", forAll genStackSet prop_screens_current)
    , ("mapLayout id", forAll genStackSet prop_mapLayout_id)
    , ("Full layout places only the focused window", prop_fullLayout_places_only_focused)
    , ("Message re-exports support custom instances and xmonad messages",
       property prop_message_reexport_roundtrip)
    ]
