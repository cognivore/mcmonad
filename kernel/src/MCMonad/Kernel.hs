-- | Turn a StackSet edit into a display plan. The only callback is a
-- layout for a single screen. It cannot determine which windows float,
-- which workspaces are visible, or which application receives focus.
module MCMonad.Kernel
    ( module MCMonad.Kernel.Types
    , Snapshot(..), Transition, transition, initialLayout, reassertLayout, destination, retainedNative
    , Problem(..), explainProblem
    , LayoutResult, Plan(..), Frames, assignments, project, projectWithMoves
    , LayoutFault(..), explainLayoutFault
    , ensureUnique, stackWindows, hiddenWindows, visibleFocus, raiseOrder, windowsToPark, stillNative
    , canReplace, replaceWindowIdentity, placeManaged
    ) where

import Control.Monad (mfilter)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import Data.Set (Set)
import qualified Data.Set as S
import Data.Word (Word32)
import qualified XMonad.StackSet as W

import MCMonad.Kernel.Focus (visibleScreenWindows)
import MCMonad.Kernel.Geometry (absoluteFrame, nativeFrameOn, validFrame, validScreen)
import MCMonad.Kernel.Types

type Frame = (WindowRef, Rectangle)
type Workspace l = W.Workspace String l WindowRef
type LayoutResult l = ([Frame], Maybe l)

-- | The previous pass and the policies relevant to this edit. At startup
-- the old desktop may already have stacks despite no window being mapped.
data Snapshot l = Snapshot
    { desktop :: !(Desktop l)
    , mapped :: !(Set WindowRef)
    , sticky :: !(Set WindowRef)
    , native :: !(Map WindowRef Rectangle)
    , pending :: !(Set WindowRef)
    }

-- | Only 'transition' can produce an edit with unique workspace, screen and
-- window ownership and usable floating frames. Keep the fields private.
data Transition l = Transition
    { previous :: !(Snapshot l)
    , previouslyHidden :: Set WindowRef
    , proposed :: !(Desktop l)
    , natives :: !(Map WindowRef Rectangle)
    , floats :: ![Frame]
    , nativeFrames :: ![Frame]
    }

destination :: Transition l -> Desktop l
destination = proposed

retainedNative :: Transition l -> Map WindowRef Rectangle
retainedNative = natives

-- | Reasons an edit cannot be published. Never retain a workspace name,
-- title or layout payload in the diagnostic.
data Problem = DuplicateWorkspace | DuplicateScreen !ScreenId
             | DuplicateWindow !Word32 | InvalidScreen !ScreenId
             | InvalidFloat !WindowRef
    deriving (Eq, Show)

explainProblem :: Problem -> String
explainProblem DuplicateWorkspace =
    "Two workspaces have the same tag. Each layout needs a unique workspace."
explainProblem (DuplicateScreen screen) =
    "Screen " ++ show screen ++ " occurs twice. Each screen must own exactly one workspace."
explainProblem (DuplicateWindow wid) =
    "Window number " ++ show wid ++ " occurs twice. The daemon can address only one owner."
explainProblem (InvalidScreen screen) =
    "Screen " ++ show screen ++ " needs finite edges, positive width and positive height to host a layout."
explainProblem (InvalidFloat w) =
    "The floating frame for window " ++ show (wrWindowId w)
    ++ " is non-finite or has a negative size. It cannot be applied."

-- | Enumeration restores logical stacks, but no previous parking commands
-- can be assumed. Even an empty current workspace needs its first sweep.
initialLayout :: Snapshot l -> Either Problem (Transition l)
initialLayout before = reassertLayout before { mapped = S.empty }

-- | Switching Spaces can bring parked windows back without changing
-- the layout. Forget the prior hide, but keep visible native windows
-- mapped so an AppKit-owned frame need not be written again.
reassertLayout :: Snapshot l -> Either Problem (Transition l)
reassertLayout before = do
    change <- transition id before
    pure change { previouslyHidden = S.empty }

-- | Check the raw edit before a sticky move can collapse duplicate slots.
-- W.allWindows removes duplicates, so inspect the raw zippers. On a valid
-- StackSet, shifting and focusing a sticky window preserve unique ownership.
transition :: (Desktop l -> Desktop l) -> Snapshot l -> Either Problem (Transition l)
transition edit old = do
    ensureUnique (const DuplicateWorkspace) (map W.tag (W.workspaces edited))
    ensureUnique DuplicateScreen (map W.screen (W.screens edited))
    ensureUnique DuplicateWindow (map wrWindowId (stackWindows edited))
    mapM_ checkScreen (W.screens edited)
    mapM_ checkFrame floating
    mapM_ checkFrame (M.toList kept)
    mapM_ checkFrame placements
    pure (Transition old hidden ws (M.union (M.fromList placements) kept) floating placements)
  where
    hidden = S.fromList (hiddenWindows (sticky old) (desktop old))
    edited = edit (desktop old)
    ws = followSticky (sticky old) (desktop old) edited
    kept = retain ws (pending old) (native old)
    -- Preserve wire order: ordinary floats by identity, native ones
    -- by screen and stack. Both derive their home from the workspace.
    visibleFloats =
        [ (w, W.screenDetail screen, rect, M.lookup w kept)
        | screen <- W.screens ws, w <- members (W.workspace screen)
        , Just rect <- [M.lookup w (W.floating ws)] ]
    placements = [ (w, nativeFrameOn ws (screenRect home) r)
                 | (w, home, _, Just r) <- visibleFloats ]
    floating = sortOn fst [ (w, absoluteFrame home rect)
                          | (w, home, rect, Nothing) <- visibleFloats ]
    checkScreen s
        | validScreen (screenRect (W.screenDetail s)) = Right ()
        | otherwise = Left (InvalidScreen (W.screen s))
    checkFrame (w, r)
        | validFrame r = Right ()
        | otherwise = Left (InvalidFloat w)

-- | Report the first repeated key without forcing the rest of the input.
ensureUnique :: Ord a => (a -> e) -> [a] -> Either e ()
ensureUnique problem = go S.empty
  where
    go _ [] = Right ()
    go seen (x:xs)
        | S.size extended == S.size seen = Left (problem x)
        | otherwise = go extended xs
      where extended = S.insert x seen

-- | Stack positions in workspace order. Keep duplicates visible to the
-- transition check. Callers that need a set can build one directly.
stackWindows :: W.StackSet i l a sid sd -> [a]
stackWindows = concatMap members . W.workspaces

members :: W.Workspace i l a -> [a]
members = W.integrate' . W.stack

-- | A sticky window moves with its display only if its old workspace
-- disappeared. If the display went away there is no replacement there.
followSticky :: Set WindowRef -> Desktop l -> Desktop l -> Desktop l
followSticky pins before after
    | S.null pins = after
    | Just w <- W.peek before, S.member w pins, W.member w moved = W.focusWindow w moved
    | otherwise = moved
  where
    homes = M.fromList [ (w, W.screen s) | s <- W.screens before, w <- members (W.workspace s) ]
    shown = M.fromList [ (W.screen s, W.tag (W.workspace s)) | s <- W.screens after ]
    moved = S.foldl' move after pins
    move ws w
        | Just tag <- W.findTag w ws, tag `notElem` M.elems shown
        , Just target <- M.lookup w homes >>= (`M.lookup` shown) = W.shiftWin target w ws
        | otherwise = ws

-- | The constructor is private. Every frame belongs to exactly one of
-- a tiled window on its own display, a visible float, or a native float
-- being restored. Preserving that order also preserves IPC write order.
newtype Frames = Frames [Frame] deriving (Eq, Show)

assignments :: Frames -> [Frame]
assignments (Frames xs) = xs

data Plan l = Plan
    { result :: !(Desktop l)
    , frames :: !Frames
    , positions :: !(Map WindowRef Rectangle)
    , moving :: !(Map WindowRef Rectangle)
    , raise :: ![WindowRef]
    , park :: ![WindowRef]
    , focus :: !(Maybe WindowRef)
    , movedFocus :: !Bool
    , warp :: !(Maybe (Double, Double))
    , visible :: !(Set WindowRef)
    , settling :: !(Set WindowRef)
    , rejected :: ![(ScreenId, LayoutFault)]
    }

-- | A rejected screen keeps its previous layout state and displays its
-- focused tile in full for this pass. Empty output is a legitimate layout.
data LayoutFault = LayoutUnavailable | ForeignTile !WindowRef
                 | DuplicateTile !WindowRef | InvalidTile !WindowRef
    deriving (Eq, Show)

explainLayoutFault :: LayoutFault -> String
explainLayoutFault LayoutUnavailable =
    "The configured layout failed before it supplied frames. Exception text is withheld."
explainLayoutFault (ForeignTile w) =
    "The layout targeted window " ++ show (wrWindowId w) ++ " outside its tiled stack."
explainLayoutFault (DuplicateTile w) =
    "The layout supplied more than one frame for window " ++ show (wrWindowId w) ++ "."
explainLayoutFault (InvalidTile w) =
    "The layout gave window " ++ show (wrWindowId w) ++ " a non-finite frame or a negative size."

-- | The callback receives only a nonempty tiled stack. The real interpreter
-- runs the user's layout in M. Pure callers may use Identity. Request order
-- follows StackSet screen order, beginning with the focused display.
project :: Applicative f
        => (Workspace l -> Rectangle -> f (Maybe (LayoutResult l)))
        -> Transition l -> f (Plan l)
project = projectWithMoves S.empty Nothing

-- | A native move stays in flight until the application acknowledges it
-- or a user takes over. Only a repair of this exact target may repeat it.
projectWithMoves :: Applicative f
    => Set WindowRef -> Maybe Frame
    -> (Workspace l -> Rectangle -> f (Maybe (LayoutResult l)))
    -> Transition l -> f (Plan l)
projectWithMoves inFlight retry arrange change =
    finish <$> render (W.current ws) <*> traverse render (W.visible ws)
  where
    ws = proposed change
    prior = previous change
    old = desktop prior
    oldMembers = S.fromList (visibleScreenWindows old)
    onScreen = visibleScreenWindows ws
    nowMembers = S.fromList onScreen
    hidden = hiddenWindows (sticky prior) ws
    floating = W.floating ws
    newFocus = W.peek ws
    changed = newFocus /= W.peek old
    switched = W.currentTag ws /= W.currentTag old
    screenChanged = W.screen (W.current ws) /= W.screen (W.current old)

    -- Give the layout only the tiles. Put its update back on the
    -- original screen, including the floats, without visiting hidden layouts.
    render screen = case W.stack wsp >>= W.filter (`M.notMember` floating) of
        Nothing -> pure (screen, [], Nothing)
        Just tiled -> decide tiled <$> arrange (wsp { W.stack = Just tiled }) area
      where
        wsp = W.workspace screen
        area = screenRect (W.screenDetail screen)
        decide tiled reply = case checkTiles tiled reply of
            Left fault -> (screen, [(W.focus tiled, area)], Just (W.screen screen, fault))
            Right (rects, update) -> (maybe screen withLayout update, rects, Nothing)
        withLayout layout = screen { W.workspace = wsp { W.layout = layout } }

    finish here@(current, _, _) rest = Plan
        { result = ws { W.current = current, W.visible = [s | (s, _, _) <- rest] }
        , frames = Frames (placed ++ restored)
        , positions = known
        , moving = outstanding
        , raise = toRaise
        , park = windowsToPark sweep hidden omitted
        , focus = if changed || not (null toRaise) then visibleFocus ws shown else Nothing
        , movedFocus = changed || switched
        , warp = if switched || screenChanged
                   then center <$> (newFocus >>= (`M.lookup` known)) else Nothing
        , visible = shown
        , settling = S.union nowMembers (S.fromList hidden)
        , rejected = [issue | (_, _, Just issue) <- responses]
        }
      where
        responses = here : rest
        placed = concat [xs | (_, xs, _) <- responses] ++ floats change
        known = M.fromList placed
        translated (w,r) = M.lookup w (native prior) /= Just r
        -- A popup can still be parked even if its saved position is
        -- already on the right display. A newly opened popup has no
        -- previous park to undo and keeps its app-owned geometry.
        outstanding = M.fromList
            [ p | p@(w,_) <- nativeFrames change
            , translated p || S.member w inFlight || S.member w (previouslyHidden change) ]
        restored =
            [ p | p@(w,_) <- nativeFrames change
            , S.notMember w (mapped prior) || translated p
              || (S.member w inFlight && retry == Just p) ]
        -- A displayed workspace can still have parked tiles (e.g. Full).
        -- Native floats stay on display even without a new frame write.
        shown = S.union (M.keysSet known) (S.fromList (map fst (nativeFrames change)))
        -- A hook can route a new window straight to a hidden workspace.
        sweep = nowMembers /= oldMembers || shown /= mapped prior
             || any (`S.notMember` previouslyHidden change) hidden
        omitted = filter (`S.notMember` shown) onScreen
        incoming = [w | w <- onScreen, S.notMember w oldMembers, S.member w shown]
        toRaise = raiseOrder (M.keysSet floating) incoming onScreen
        center (Rectangle x y w h) = (x + w / 2, y + h / 2)

-- | A layout may omit tiles (Full does), but never name a window twice
-- or name one from another stack. Checking the first violation bounds
-- consumption to at most one more output than there are input tiles.
checkTiles :: W.Stack WindowRef -> Maybe (LayoutResult l) -> Either LayoutFault (LayoutResult l)
checkTiles _ Nothing = Left LayoutUnavailable
checkTiles stack (Just answer@(xs, _)) = go S.empty xs
  where
    allowed = S.fromList (W.integrate stack)
    go _ [] = Right answer
    go seen ((w, r):rest)
        | S.notMember w allowed = Left (ForeignTile w)
        | S.member w seen = Left (DuplicateTile w)
        | not (validFrame r) = Left (InvalidTile w)
        | otherwise = go (S.insert w seen) rest

-- | Preserve the logical focus of an omitted tile without activating it.
visibleFocus :: Desktop l -> Set WindowRef -> Maybe WindowRef
visibleFocus ws shown = mfilter (`S.member` shown) (W.peek ws)

hiddenWindows :: Set WindowRef -> Desktop l -> [WindowRef]
hiddenWindows pins ws = [ w | wsp <- W.hidden ws, w <- members wsp, S.notMember w pins ]

-- | The windows to bring to the front after a pass, last on top, given
-- the floating windows, the windows that just came on screen and all
-- visible windows. Nothing is raised unless something came on screen:
-- raising on every pass moves keyboard focus between an application's
-- windows. When something did, the new tiled windows go up first and
-- then every visible floating window, new or not, so that a float that
-- was already there (a sticky one, say) is not buried by the tiles that
-- just arrived.
raiseOrder :: Ord a => S.Set a -> [a] -> [a] -> [a]
raiseOrder floatSet shown displayed
    | null shown = []
    | otherwise  = filter (not . isFloat) shown ++ filter isFloat displayed
  where isFloat = (`S.member` floatSet)

-- | Retain the frame of a native float during a lazy restore but forget
-- it as soon as the user sinks the live window into the layout.
stillNative :: Ord a => W.StackSet i l a sid sd -> M.Map a pending -> M.Map a r -> M.Map a r
stillNative ws waiting = retain ws (M.keysSet waiting)

retain :: Ord a => W.StackSet i l a sid sd -> Set a -> Map a r -> Map a r
retain ws waiting = M.filterWithKey $ \w _ ->
    M.member w (W.floating ws) || S.member w waiting

-- | Windows to park after a pass. Orphans (windows a layout left without a
-- rect) are always parked; the windows leaving the visible set only when
-- that set changed.
windowsToPark :: Bool -> [WindowRef] -> [WindowRef] -> [WindowRef]
windowsToPark visibleChanged leaving orphaned
    | visibleChanged = leaving ++ orphaned
    | otherwise = orphaned

-- | A recognized replacement returns to its original workspace, even if
-- a hook would ignore a genuinely new window of the same application.
placeManaged
    :: WindowRef
    -> Maybe String
    -> (Desktop l -> Desktop l)
    -> Desktop l
    -> Desktop l
placeManaged wr originTag transform ws =
    maybe id (`W.shiftWin` wr) originTag (reinstateIfDropped (transform (W.insertUp wr ws)))
  where
    reinstateIfDropped ws'
        | isJust originTag && not (W.member wr ws') = W.insertUp wr ws'
        | otherwise = ws'

-- | Only a fresh window of the same application can inherit a slot. An
-- exact re-offer is harmless. A create for its live sibling is unrelated.
canReplace :: Desktop l -> WindowRef -> WindowRef -> Bool
canReplace ws old new =
    wrPid old == wrPid new && W.member old ws &&
    (old == new || all (all ((/= wrWindowId new) . wrWindowId) . members) (W.workspaces ws))

-- | A replacement keeps the exact stack slot and floating geometry. A
-- duplicate create for an existing window cannot claim another slot.
replaceWindowIdentity
    :: Ord a => a -> a
    -> W.StackSet String l a ScreenId ScreenDetail
    -> W.StackSet String l a ScreenId ScreenDetail
replaceWindowIdentity old new ws
    | old == new || W.member new ws || not (W.member old ws) = ws
    | otherwise = (W.mapWorkspace replaceInWorkspace ws)
        { W.floating = case M.lookup old (W.floating ws) of
            Just rect -> M.insert new rect (M.delete old (W.floating ws))
            Nothing   -> W.floating ws
        }
  where
    replaceInWorkspace wsp = wsp { W.stack = fmap (fmap sub) (W.stack wsp) }
    sub w = if w == old then new else w
