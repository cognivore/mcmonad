module Properties.Geometry (properties) where

import qualified Data.List as L
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Time.Clock (addUTCTime, diffUTCTime)
import MCMonad.Core
    ( WindowRef(..), ScreenId, ScreenDetail(..), Rectangle(..), ParkRetries(..) )
import MCMonad.Layout (splitHorizontally, splitHorizontallyBy, tile)
import MCMonad.Operations
    ( frameIsParked, parkRetry, maxParkRetries, windowsToPark, raiseOrder, stillNative
    , screenAt, rectOverlapArea, crossedScreenTag, nativeFrameOn
    , RepairStep(..), repairStep, maxRepairAttempts, attributeIgnoredWindows
    )
import Properties.Fixtures
import Test.QuickCheck
import qualified XMonad.StackSet as W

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

-- However a hidden window's reports are spaced, it is parked again at most
-- 'maxParkRetries' times in any second that starts with a retry, and the
-- first report after a quiet second is always answered.
prop_parkRetry_bounded :: Property
prop_parkRetry_bounded = forAllShrink (listOf gap) (shrinkList shrink) $ \gaps ->
    let times = scanl (\t ms -> addUTCTime (fromIntegral ms / 1000) t) originBase gaps
        step (asked, answered) t = case parkRetry t asked of
            Just r  -> (Just r, (t, r) : answered)
            Nothing -> (asked, answered)
        (_, retries) = foldl step (Nothing, []) times
        perSecond = Map.fromListWith (+) [ (prSince r, 1 :: Int) | (_, r) <- retries ]
        quiet = [ t | (s, t) <- zip times (drop 1 times), diffUTCTime t s >= 1 ]
    in counterexample (show perSecond) (all (<= maxParkRetries) perSecond)
       .&&. all (\(t, r) -> diffUTCTime t (prSince r) < 1) retries
       .&&. all (`elem` map fst retries) quiet
  where
    -- QuickCheck's default sizes rarely reach even one second. Exercise
    -- both rapid retries and the reset at the exact one-second boundary.
    gap = frequency [(4, chooseInt (0, 100)), (1, pure 1000), (1, chooseInt (101, 1500))]

-- A native float stays one while it floats or waits to be restored, and no
-- longer; the frame recorded for it is not touched.
prop_stillNative :: [(NonNegative Int, Bool, Bool)] -> Property
prop_stillNative windows' =
    let natives  = Map.fromList [ (w, show w) | (w, _, _) <- entries ]
        pending  = Map.fromList [ (w, ()) | (w, _, True) <- entries ]
        floats   = [ w | (w, True, _) <- entries ]
        entries  = L.nubBy (\(a, _, _) (b, _, _) -> a == b)
                       [ (w, floated, held) | (NonNegative w, floated, held) <- windows' ]
        ws :: W.StackSet String () Int ScreenId ScreenDetail
        ws = foldr (\w -> W.float w (W.RationalRect 0 0 1 1) . W.insertUp w)
                   (W.new () ["a", "b"] (map snd twoScreens)) floats
    in stillNative ws pending natives
        === Map.fromList [ (w, show w) | (w, floated, held) <- entries, floated || held ]

-- Raising after a pass: nothing unless something came on screen; then the
-- new tiles, then every visible float, each window once.
prop_raiseOrder :: Property
prop_raiseOrder =
    forWindows $ \fs ->
    forWindows $ \extra ->
    forWindows $ \shownRaw ->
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

-- Brain-side attribution of ignored windows to the queried screen
prop_attributeIgnored_home_screen :: Bool
prop_attributeIgnored_home_screen =
    attributeIgnoredWindows ignored twoScreenSet leftFrame facts == [50]
        && attributeIgnoredWindows ignored twoScreenSet rightFrame facts == [51]
  where
    ignored = Set.fromList [WindowRef 50 1, WindowRef 51 1, WindowRef 52 1]
    facts =
        [ (50, 1, Rectangle 100 100 200 200)          -- on the first screen
        , (51, 1, Rectangle 3500 200 300 300)         -- on the second screen
        , (52, 1, Rectangle 9000 9000 400 300)        -- parked: overlaps no screen
        , (53, 1, Rectangle 100 100 200 200)          -- not ignored
        ]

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
    forAll genScreenDetail $ \(SD r) -> crossedScreenTag w r ss == Nothing

-- Dropping a managed window onto the other screen reassigns it to that screen's tag
prop_crossedScreenTag_moves_to_other_screen :: Bool
prop_crossedScreenTag_moves_to_other_screen =
    let w = WindowRef 1 1
        ss = W.insertUp w twoScreenSet
    in crossedScreenTag w rightFrame ss == Just "b"
       && crossedScreenTag w leftFrame ss == Nothing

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

-- Compare the public horizontal operations with direct X coordinates.
-- Negative origins and noninteger screen points occur across displays.
prop_horizontalSlices :: Property
prop_horizontalSlices = forAll genScreenDetail $ \(SD r@(Rectangle x y w h)) ->
    forAll (chooseInt (-1, 32)) $ \n ->
    forAll (elements [0, 0.1, 1/3, 0.5, 0.75, 1]) $ \fraction ->
    let width = w / fromIntegral n
        columns = [Rectangle (x + fromIntegral i * width) y width h | i <- [0 .. n - 1]]
        left = w * fraction
        pair = (Rectangle x y left h, Rectangle (x + left) y (w - left) h)
    in conjoin [ splitHorizontally n r === columns
               , splitHorizontallyBy fraction r === pair
               , tile fraction r 1 2 === [fst pair, snd pair] ]

properties :: [(String, Property)]
properties =
    [ ("Horizontal slices preserve display origins, heights and fractional widths", prop_horizontalSlices)
    , ("park: off the left edge is parked", prop_parkCorner_parked_off_left_edge)
    , ("park: three screens in a row", prop_parkCorner_three_in_a_row)
    , ("park: second-screen tile is not parked", prop_parkCorner_tiled_on_second_screen)
    , ("park: second-screen half tile is not parked", prop_parkCorner_half_tile_on_second_screen)
    , ("park: first-screen corner is parked", prop_parkCorner_parked_on_first_screen)
    , ("park: second-screen corner is parked", prop_parkCorner_parked_on_second_screen)
    , ("park: un-park sweep is drift", prop_parkCorner_rejects_unpark_sweep)
    , ("parking: retries are bounded, quiet ones answered", prop_parkRetry_bounded)
    , ("native floats: only while floating or awaiting restore", property prop_stillNative)
    , ("raise: new tiles then every visible float", prop_raiseOrder)
    , ("parking: unchanged set parks only orphans",
       forWindows $ \ws -> forWindows (prop_windowsToPark_unchanged_parks_orphans ws))
    , ("parking: changed set parks leavers and orphans",
       forWindows $ \ws -> forWindows (prop_windowsToPark_changed_parks_both ws))
    , ("ignored: attributed to nearest screen, parked excluded",
       property prop_attributeIgnored_home_screen)
    , ("overlap area is symmetric",
       forAll genScreenDetail $ \d -> forAll genScreenDetail (prop_rectOverlapArea_symmetric d))
    , ("overlap area is non-negative",
       forAll genScreenDetail $ \d -> forAll genScreenDetail (prop_rectOverlapArea_nonnegative d))
    , ("overlap area of adjacent rects is zero",
       forAll genScreenDetail prop_rectOverlapArea_adjacent_is_zero)
    , ("screenAt picks the greatest overlap",
       forAll genStackSet $ \ss -> forAll genScreenDetail (prop_screenAt_picks_max_overlap ss))
    , ("native float moves once and keeps its size", prop_nativeFrameOn)
    , ("crossed: same screen is no reassignment",
       forAll genStackSet prop_crossedScreenTag_same_screen_is_nothing)
    , ("crossed: unmanaged window is no reassignment",
       forWindowAndStack (flip prop_crossedScreenTag_nonmember_is_nothing))
    , ("crossed: drop on other screen reassigns", property prop_crossedScreenTag_moves_to_other_screen)
    , ("repair: exact match settles", forAll genScreenDetail prop_repairStep_exact_match_forgets)
    , ("repair: position mismatch is re-sent",
       forAll genScreenDetail prop_repairStep_position_mismatch_resends)
    , ("repair: frame re-sent until the attempt cap",
       forAll genScreenDetail prop_repairStep_resends_until_cap)
    ]
