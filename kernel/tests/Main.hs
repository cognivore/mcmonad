-- The graph is complete because the public edit is any StackSet -> StackSet.
-- Check every ordered pair, including self-loops, comparing the entire next
-- desktop, cache and display decisions. The model uses plain rows, not the
-- StackSet operations or projection helpers under test.
module Main (main) where

import Control.Monad (forM_, replicateM, unless, when)
import Data.Functor.Identity (Identity(..))
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.Maybe (listToMaybe)
import qualified Data.Set as S
import Data.Time.Clock (addUTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import qualified XMonad.StackSet as W

import MCMonad.Kernel (Desktop, Rectangle(..), ScreenDetail(..), ScreenId(..), WindowRef(..))
import qualified MCMonad.Kernel as K
import qualified MCMonad.Kernel.Affinity as A
import qualified MCMonad.Kernel.Focus as F
import qualified MCMonad.Kernel.Geometry as G

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect why wanted got = unless (wanted == got) $
    fail (why ++ "\nExpected " ++ show wanted ++ "\nObserved " ++ show got)

accept :: String -> Either K.Problem a -> IO a
accept why = either (\problem -> fail (why ++ "\n" ++ K.explainProblem problem)) pure

a, b, c, d, e :: WindowRef
a = WindowRef 1 42
b = WindowRef 2 42  -- a different window in the same app
c = WindowRef 3 77
d = WindowRef 4 81
e = WindowRef 5 42

screen, other, floating, native :: Rectangle
screen = Rectangle 10 30 1000 800
other = Rectangle (-790) 0 800 600
floating = Rectangle 110 230 500 400
native = Rectangle 51 89 180 260

relative :: W.RationalRect
relative = W.RationalRect 0.1 0.25 0.5 0.5

data Kind = Tile | Float | Native deriving (Eq, Show)
type Slot = (WindowRef, Kind)
data Row = Empty | One Slot | Two Slot Slot Bool deriving (Eq, Show)
data State = State String Row Row deriving (Eq, Show)
data Policy = All | Full deriving Show

slots :: Row -> [Slot]
slots Empty = []
slots (One x) = [x]
slots (Two x y _) = [x, y]

selected :: Row -> Maybe Slot
selected Empty = Nothing
selected (One x) = Just x
selected (Two x y first) = Just (if first then x else y)

-- Each window is absent, on the active row, or on the hidden row.
-- For two windows in the same row include both orders and both foci.
states :: [State]
states = [State tag front back | tag <- ["A", "B"], front <- rows, back <- rows
         , all (\(w, _) -> all ((/= w) . fst) (slots back)) (slots front)]
  where
    choices = [(w, k) | w <- [a,b], k <- [Tile,Float,Native]]
    rows = Empty : map One choices ++
        [Two x y first | x <- choices, y <- choices, fst x /= fst y, first <- [True,False]]

desktop :: State -> Desktop ()
desktop (State tag front back) =
    W.StackSet (W.Screen (room tag front) (S 0) (SD screen)) [] [room away back] floats
  where
    away = if tag == "A" then "B" else "A"
    room name row = W.Workspace name () (zipper row)
    zipper Empty = Nothing
    zipper (One (w,_)) = Just (W.Stack w [] [])
    zipper (Two (x,_) (y,_) True) = Just (W.Stack x [] [y])
    zipper (Two (x,_) (y,_) False) = Just (W.Stack y [x] [])
    floats = M.fromList [(w,relative) | (w,k) <- slots front ++ slots back, k /= Tile]

-- A management hook can install a native frame before calling windows.
-- Include stale native entries for closed and sunk windows, as occurs
-- when that frame is relinquished by the edit.
edge :: State -> State -> IO ()
edge old@(State prev shown away) new@(State tag here hidden) = do
    let before = map fst (slots shown)
        now = map fst (slots here)
        elsewhere = map fst (slots hidden)
        live = slots here ++ slots hidden
        cache = M.fromList [(w,native) | (w,Native) <- live]
        stale = M.fromList [(w,native) | (w,Native) <- slots shown ++ slots away
                                      , lookup w live /= Just Float]
        input = K.Snapshot (desktop old) (S.fromList before) S.empty (M.union cache stale) S.empty
        moved = prev /= tag
        goal = fst <$> selected here
        changed = goal /= (fst <$> selected shown)
        added = [(w,k) | (w,k) <- slots here, w `notElem` before]
        tiles = [w | (w,Tile) <- slots here]
        chosen = case selected here of
            Just (w,Tile) -> Just w
            _ -> listToMaybe tiles
        calls = [(tag,tiles,chosen,screen) | not (null tiles)]
        restored = [(w,native) | (w,Native) <- added]
        floated = sort [w | (w,Float) <- slots here]
        pointer = case selected here of
            Just (_,Tile) | moved -> Just (510,430)
            Just (_,Float) | moved -> Just (360,430)
            _ -> Nothing
        context = show old ++ " -> " ++ show new
    change <- accept context (K.transition (const (desktop new)) input)
    expect (context ++ " native cache") cache (K.retainedNative change)
    forM_ [All,Full] $ \policy -> do
        let arrange room area =
                let members = W.integrate' (W.stack room)
                    target = W.focus <$> W.stack room
                    windows = case policy of
                        All -> members
                        Full -> maybe [] pure target
                in ([(W.tag room,members,target,area)], Just ([(w,area) | w <- windows],Nothing))
            (actualCalls,plan) = K.project arrange change
            drawn = case policy of
                All -> tiles
                Full -> maybe [] pure chosen
            placed = [(w,screen) | w <- drawn] ++ [(w,floating) | w <- floated]
            presented = [w | (w,k) <- slots here, k /= Tile || w `elem` drawn]
            arriving = [(w,k) | (w,k) <- added, w `elem` presented]
            raised = if null arriving then [] else
                [w | (w,Tile) <- arriving] ++ [w | (w,k) <- slots here, k /= Tile]
            sweep = sort before /= sort now || sort before /= sort presented
                 || any (`notElem` map fst (slots away)) elsewhere
            parked = (if sweep then elsewhere else [])
                  ++ [w | w <- tiles, w `notElem` drawn]
            check field = context ++ " / " ++ show policy ++ " / " ++ field
        expect (check "layout inputs") calls actualCalls
        expect (check "valid layout") [] (K.rejected plan)
        expect (check "desktop") (desktop new) (K.result plan)
        expect (check "frame order") (placed ++ restored) (K.assignments (K.frames plan))
        expect (check "positions") (M.fromList placed) (K.positions plan)
        expect (check "raise") raised (K.raise plan)
        expect (check "park") parked (K.park plan)
        expect (check "focus") (if changed || not (null raised) then goal else Nothing) (K.focus plan)
        expect (check "focus guard") (moved || changed) (K.movedFocus plan)
        expect (check "warp") pointer (K.warp plan)
        expect (check "visible") (S.fromList presented) (K.visible plan)
        expect (check "settling") (S.fromList (now ++ elsewhere)) (K.settling plan)
        when (old == new) $ do
            repeated <- accept context (K.reassertLayout input { K.mapped = S.fromList presented })
            let (afterCalls, after) = K.project arrange repeated
                omitted = [w | w <- tiles, w `notElem` drawn]
            expect (check "Space change layout inputs") calls afterCalls
            expect (check "Space change parking order") (elsewhere ++ omitted) (K.park after)
            expect (check "no native writes on a Space change") placed (K.assignments (K.frames after))
            expect (check "no raises on a Space change") [] (K.raise after)
            expect (check "no focus request on a Space change") Nothing (K.focus after)
            expect (check "no pointer warp on a Space change") Nothing (K.warp after)


-- A second display and a hidden workspace provide tempting foreign
-- identities. The left monitor has negative coordinates. The current
-- workspace contains two tiles (focused second) and one float.
multi :: Desktop Int
multi = W.StackSet
    (W.Screen (room "A" (W.Stack b [a] [c])) (S 0) (SD screen))
    [W.Screen (room "B" (W.Stack d [] [])) (S 1) (SD other)]
    [room "C" (W.Stack e [] [])] (M.singleton c relative)
  where
    room name stack = W.Workspace name 0 (Just stack)

snapshot :: K.Snapshot Int
snapshot = K.Snapshot multi (S.fromList [a,b,c,d]) S.empty M.empty S.empty

-- Every output of length 0..3 over this nine-element alphabet, including
-- invalid coordinates, a stale PID and each kind of foreign ownership.
-- More than two outputs always force a fault by the pigeonhole principle.
layouts :: IO ()
layouts = do
    let frame = Rectangle 60 50 88 99
        x = (a,frame)
        y = (b,frame)
        alphabet = [x, y, (c,frame), (d,frame), (e,frame), (WindowRef 1 100,frame)
                   ,(a,frame { rect_w = -1 }), (a,frame { rect_h = 0/0 })
                   ,(b,frame { rect_x = 1/0 })]
        answers = concat [replicateM n alphabet | n <- [0..3]]
    change <- accept "Two displays" (K.transition id snapshot)
    let check witness proposed legal expected = do
            let reply ws area
                    | W.tag ws == "A" = Identity proposed
                    | otherwise = Identity (Just ([(d,area)],Just 2))
                plan = runIdentity (K.project reply change)
                checkResult field = witness ++ " / " ++ field
                versions = [(W.tag ws,W.layout ws) | ws <- W.workspaces (K.result plan)]
            expect (checkResult "assignments") (expected ++ [(d,other),(c,floating)])
                (K.assignments (K.frames plan))
            expect (checkResult "per-screen state")
                [("A",if legal then 1 else 0),("B",2),("C",0)] versions
            expect (checkResult "layout updates preserve whole stacks, including floats")
                (W.mapLayout (const ()) multi) (W.mapLayout (const ()) (K.result plan))
            expect (checkResult "fault locality") [S 0 | not legal] (map fst (K.rejected plan))
            let omitted = [w | w <- [a,b], w `notElem` map fst expected]
            expect (checkResult "omissions") ([e | not (null omitted)] ++ omitted) (K.park plan)
            expect (checkResult "visible") (S.fromList (c:d:map fst expected)) (K.visible plan)
            again <- accept witness (K.transition id snapshot { K.mapped = K.visible plan })
            let repeated = runIdentity (K.project reply again)
            expect (checkResult "no extra hidden sweep on replay") omitted (K.park repeated)
            expect (checkResult "no extra raises on replay") [] (K.raise repeated)
            rescreen <- accept witness (K.reassertLayout snapshot { K.mapped = K.visible plan })
            let refreshed = runIdentity (K.project reply rescreen)
            expect (checkResult "hide both hidden and omitted on rescreen") (e : omitted) (K.park refreshed)
            expect (checkResult "rescreen preserves tile assignment") (K.frames repeated) (K.frames refreshed)
    expect "Number of finite layout replies" 820 (length answers)
    forM_ answers $ \xs -> do
        let legal = xs `elem` [[],[x],[y],[x,y],[y,x]]
        check (show xs) (Just (xs,Just 1)) legal (if legal then xs else [(b,screen)])
    check "Failed layout" Nothing False [(b,screen)]
    check "Unbounded answer" (Just (repeat x,Just 1)) False [(b,screen)]
    putStrLn "820 layout replies, plus failure and infinite repetition, checked on two displays."

invalidEdits :: IO ()
invalidEdits = do
    expect "No enumerated windows" (Right ()) (K.ensureUnique id ([] :: [WindowRef]))
    expect "One window" (Right ()) (K.ensureUnique id [a])
    expect "Stop at the first duplicate, even if the answer is unbounded"
        (Left b) (K.ensureUnique id (cycle [b,a]))
    let refuse why expected old ws =
            expect why (Left expected) (() <$ K.transition (const ws) old)
        overlap w = multi { W.hidden = [W.Workspace "C" 0 (Just (W.Stack w [] []))] }
        current = W.current multi
    refuse "Duplicate tags" K.DuplicateWorkspace snapshot
        multi { W.hidden = [W.workspace current] }
    refuse "Duplicate screens" (K.DuplicateScreen (S 0)) snapshot
        multi { W.visible = [s { W.screen = S 0 } | s <- W.visible multi] }
    forM_ [a, WindowRef 1 99] $ \w -> do
        refuse "Duplicate physical identity" (K.DuplicateWindow 1) snapshot (overlap w)
        expect "An existing sibling cannot inherit another slot"
            False (K.canReplace multi b w)
    forM_ [screen { rect_h = 1/0 }, screen { rect_w = 0 }, screen { rect_h = 0 }] $ \r ->
        refuse "A screen needs a usable coordinate system" (K.InvalidScreen (S 0)) snapshot
            multi { W.current = current { W.screenDetail = SD r } }
    refuse "Invalid float" (K.InvalidFloat c) snapshot
        (W.float c (W.RationalRect 0 0 (-1) 1) multi)
    refuse "Invalid native frame" (K.InvalidFloat c)
        snapshot { K.native = M.singleton c (native { rect_y = 0/0 }) } multi
    expect "A collapsed tile is a valid layout" True (G.validFrame (Rectangle (-1) (-1) 0 0))
    expect "A float keeps its coordinates across a drag" (Just floating)
        (G.absoluteFrame (SD screen) <$> G.relativeFrame (SD screen) floating)
    expect "A display cannot collapse to zero width" Nothing
        (G.relativeFrame (SD (screen { rect_w = 0 })) floating)
    expect "An overflowing offset cannot become a rational" Nothing
        (G.relativeFrame (SD (screen { rect_x = -1e308 })) (floating { rect_x = 1e308 }))
    expect "A finite frame cannot overflow its pointer target"
        False (G.validFrame (Rectangle 1.7e308 0 1.7e308 1))
    let waiting = snapshot { K.desktop = W.delete b multi, K.native = M.singleton b native
                           , K.pending = S.singleton b }
    restored <- accept "Pending native window" (K.transition (const multi) waiting)
    expect "Wait before dropping the native frame" (K.native waiting) (K.retainedNative restored)
    let plan = runIdentity (K.project draw restored)
    expect "A pending restore must not emit a second frame for a live tile"
        [(a,screen),(b,screen),(d,other),(c,floating)] (K.assignments (K.frames plan))

draw :: W.Workspace String l WindowRef -> Rectangle -> Identity (Maybe (K.LayoutResult l))
draw room area = Identity (Just ([(w,area) | w <- W.integrate' (W.stack room)], Nothing))

policies :: IO ()
policies = do
    let pinned = snapshot { K.sticky = S.singleton c }
        step why edit old = do
            next <- accept why (K.transition edit old)
            pure (runIdentity (K.project draw next))
    switched <- step "Pinned float" (W.view "C") pinned
    expect "Sticky follows its own display" (Just "C") (W.findTag c (K.result switched))
    expect "Park departed tiles only" [a,b] (K.park switched)
    expect "Raise an already-visible sticky after arrivals" [e,c] (K.raise switched)
    focused <- step "Another display" (W.view "B") pinned
    expect "Sticky stays on a visible display" (Just "A") (W.findTag c (K.result focused))
    expect "Pointer uses the left display's origin" (Just (-390,300)) (K.warp focused)
    restored <- accept "Restored state" (K.initialLayout snapshot)
    let startup = runIdentity (K.project draw restored)
    expect "First pass parks restored hidden windows" [e] (K.park startup)
    expect "First pass does not steal focus" [] (K.raise startup)
    let live = snapshot { K.native = M.singleton c native }
        translated = Rectangle (-749) 59 180 260
        moving = S.singleton c
    shift <- accept "Move to an already visible display" (K.transition (W.shiftWin "B" c) live)
    let shifted = runIdentity (K.project draw shift)
        onLeft = live { K.desktop = K.result shifted, K.native = K.retainedNative shift }
        nativeWrites = filter ((== c) . fst) . K.assignments . K.frames
    expect "Move once with both screens visible" [(c,translated)] (nativeWrites shifted)
    expect "Await only the translated frame" (M.singleton c translated) (K.moving shifted)
    again <- accept "Relayout during translation" (K.transition id onLeft)
    let retry target = runIdentity (K.projectWithMoves moving target draw again)
    expect "Relayout leaves native frames alone" [] (nativeWrites (retry Nothing))
    expect "Previous display cannot restart a repair" [] (nativeWrites (retry (Just (c,native))))
    expect "Repair only the current target" [(c,translated)] (nativeWrites (retry (Just (c,translated))))
    expect "Acknowledged move ignores a late retry" []
        (nativeWrites (runIdentity (K.projectWithMoves S.empty (Just (c,translated)) draw again)))
    -- B now comes first, with one ordinary and one native float per
    -- screen. The hidden native must retain its geometry without a write.
    let both = (W.view "B" (W.shiftWin "B" b multi))
            { W.floating = M.fromList [(w,relative) | w <- [a,b,c,d,e]] }
        allFloats = snapshot { K.desktop = both, K.mapped = S.empty
                             , K.native = M.fromList [(w,native) | w <- [c,d,e]] }
    floats <- accept "Two screens of floats" (K.transition id allFloats)
    let (visits, ordered) = K.project (\ws _ -> ([W.tag ws], Nothing)) floats
    expect "No tiled layout on either screen" [] visits
    expect "Ordinary floats by identity, native floats by screen"
        [(a,floating), (b,Rectangle (-710) 150 400 300), (d,translated), (c,native)]
        (K.assignments (K.frames ordered))
    expect "Hidden native geometry survives" (Just native) (M.lookup e (K.retainedNative floats))
    let roles = M.fromList [(S 0,A.Primary),(S 1,A.Secondary)]
        rules = [A.Pin A.Secondary ["B","C"]]
        focusHidden = A.focusByRole rules roles M.empty ["A","B","C"] e
    routed <- step "Role focus" focusHidden snapshot
    expect "Confirmed hidden target goes to its display"
        (M.fromList [("A",S 0),("C",S 1)]) (A.visibleAffinities (K.result routed))
    expect "Focus the exact confirmed sibling" (Just e) (K.focus routed)
    expect "A visibility echo cannot switch workspaces" Nothing (F.resolveFocusedWindow 5 42 multi)
    expect "A recycled number cannot move focus" Nothing (F.resolveFocusedWindow 1 10 multi)
    expect "A same-PID sibling can move focus" (Just (W.focusWindow a multi))
        (F.resolveFocusedWindow 1 42 multi)
    expect "A duplicate screen report cannot reassign workspaces" Nothing
        (A.reassignScreens [(S 0,SD screen),(S 0,SD other)] multi)
    case A.reassignScreens [(S 0,SD screen)] (K.result routed) of
        Nothing -> fail "Unplugging one of two monitors lost both displays."
        Just single -> do
            expect "Unplugging preserves the surviving workspace"
                (M.singleton "A" (S 0)) (A.visibleAffinities single)
            let back = A.reassignScreens [(S 1,SD other),(S 0,SD screen)] single
            expect "Replugging restores the orphaned workspace before older hidden ones"
                (Just (M.fromList [("A",S 0),("C",S 1)])) (A.visibleAffinities <$> back)
    let start = posixSecondsToUTCTime 0
        intent = F.armingIntent start (S.fromList [a,b]) (Just b)
        suppress t w = F.suppressFocusEcho (addUTCTime t start) w intent
    expect "Echo deadline and armed target" [True,False,True,False]
        [suppress 0.6 a, suppress 0.601 a, suppress 1 b, suppress 0 c]
    expect "Disarm after user input" False (F.suppressFocusEcho start b Nothing)
    let parkBudget = Just (G.ParkRetries start 5)
    expect "A fifth retry ends this burst" Nothing (G.parkRetry (addUTCTime 0.999 start) parkBudget)
    expect "A new burst can start after one second" (Just 1)
        (G.prAsked <$> G.parkRetry (addUTCTime 1 start) parkBudget)
    expect "A refused position exhausts its repair budget"
        [G.RepairResend,G.RepairResend,G.RepairResend,G.RepairDone]
        [G.repairStep screen (screen { rect_x = 12 }) n | n <- [0..3]]
    let repairs = M.fromList [(1,G.FrameRepair 42 screen 2),(2,G.FrameRepair 42 screen 3)]
    expect "Retain only the live PID and current frame" [(1,2)]
        (M.toList (G.frAttempts <$> G.retainRepairs (M.fromList [(a,screen),(b,other)]) repairs))
    expect "An ID reused by a different PID cannot inherit attempts" []
        (M.keys (G.retainRepairs (M.singleton (WindowRef 1 99) screen) repairs))
    expect "A matching readback settles even at the cap" G.RepairForget (G.repairStep screen screen 3)
    let exhausted = G.exhaustRepair (G.FrameRepair 42 screen 3)
    expect "The last retry is still allowed to land" Nothing
        (G.frAttempts <$> G.exhaustRepair (G.FrameRepair 42 screen 2))
    expect "Exhaustion preserves the owner, target and count" (Just (42,screen,3))
        ((\r -> (G.frPid r, G.frWant r, G.frAttempts r)) <$> exhausted)
    expect "Independent layouts cannot report this refusal twice" Nothing
        (G.frAttempts <$> (exhausted >>= G.exhaustRepair))

main :: IO ()
main = do
    expect "Number of desktop states" 206 (length states)
    forM_ states $ \old -> forM_ states (edge old)
    putStrLn "Two windows, two workspaces, one display, three placement kinds."
    putStrLn "206 states, all 42,436 directed edits, 84,872 display plans and 412 Space changes checked."
    layouts
    invalidEdits
    policies
    putStrLn "Invalid edits, pending restore, sticky, role, focus and retry checks passed."
