{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}

-- | i3/Sway-style binary tree layout.
--
-- This is a native mcmonad 'LayoutClass' that implements i3/Sway's container
-- tree model directly. Each container can be split horizontally, vertically,
-- or tabbed. The tree is reconciled against the incoming 'Stack' on each
-- layout pass, so it stays in sync with xmonad's window tracking.
module MCMonad.Layout.I3Tree
    ( -- * Layout
      I3Layout(..)
      -- * Tree
    , ITree(..)
    , SplitDir(..)
    , ContainerMode(..)
      -- * Messages
    , I3Msg(..)
      -- * Tree normalization
    , flatten
    ) where

import Control.Applicative ((<|>))
import Data.Foldable (toList)
import Data.List (find, findIndex)
import Data.Maybe (fromMaybe, listToMaybe, maybeToList)
import Data.Typeable (Typeable)
import qualified Data.Set as Set
import qualified XMonad.Core as XCore (Message)
import qualified XMonad.Layout as XLayout (Resize(..))
import qualified XMonad.StackSet as W

import MCMonad.Core

-- ---------------------------------------------------------------------------
-- Data types

-- | Split direction for a container.
data SplitDir = SplitH | SplitV
    deriving (Eq, Show, Read)

-- | Container layout mode.
data ContainerMode = Split SplitDir | Tabbed
    deriving (Eq, Show, Read)

-- | The tree. Each node is either a leaf (holding a window) or a container
-- with a layout mode, proportional weights, and children.
--
-- Normalization collapses single-child containers. The public constructors
-- and old saved layouts can also supply empty containers.
data ITree a
    = Leaf a
    | Container ContainerMode [Double] [ITree a]
    deriving (Eq, Show, Read, Foldable)

-- | Messages that 'I3Layout' responds to.
data I3Msg
    = SetSplitH            -- ^ Set next split direction to horizontal
    | SetSplitV            -- ^ Set next split direction to vertical
    | ToggleTabbed         -- ^ Toggle current container between tabbed and split
    | FocusParent          -- ^ Move structural focus up the tree
    | FocusChild           -- ^ Move structural focus down the tree
    | ResizeDir SplitDir Double
      -- ^ Directional resize: walk up from focused window to find the
      -- nearest ancestor with matching split direction, adjust weight.
      -- E.g. @ResizeDir SplitH (-0.05)@ shrinks width,
      -- @ResizeDir SplitV 0.05@ grows height.
    | MoveDir SplitDir Int
      -- ^ Directional window movement within the tree (i3's @move left\/right\/up\/down@).
      -- Walk up from focused to find a container with matching split direction,
      -- then move the window to the adjacent position. If the target is a leaf,
      -- swap. If the target is a container, move the window into it.
      -- E.g. @MoveDir SplitH 1@ moves right, @MoveDir SplitV (-1)@ moves up.
    deriving (Show, Typeable)

instance XCore.Message I3Msg

-- | The layout state. Persists across layout passes via the
-- @Maybe (layout a)@ return from 'doLayout' and 'handleMessage'.
data I3Layout a = I3Layout
    { tree        :: !(Maybe (ITree a))
    -- ^ The container tree. 'Nothing' when workspace is empty.
    , nextSplit   :: !SplitDir
    -- ^ Direction for the next window insertion (set by 'SetSplitH'/'SetSplitV').
    -- Sway behaviour: persists until explicitly changed.
    , parentDepth :: !Int
    -- ^ How many levels above the focused window's leaf the structural focus
    -- sits. 0 = leaf's direct parent. Incremented by 'FocusParent'.
    , tabbedBarH  :: !Double
    -- ^ Height in pixels reserved for each non-focused window's titlebar
    -- in tabbed containers. macOS windows have native titlebars, so this
    -- creates a stacked-titlebar effect. Default: 28.0.
    } deriving (Show, Read)

-- ---------------------------------------------------------------------------
-- LayoutClass instance

instance LayoutClass I3Layout WindowRef where

    doLayout layout rect stack =
        let flatTree = flatten (reconcile (tree layout) (nextSplit layout) stack)
            rects = renderTree (W.focus stack) (tabbedBarH layout) flatTree rect
        in pure (rects, Just layout { tree = Just flatTree })

    emptyLayout layout _ =
        pure ([], layout { tree = Nothing } <$ tree layout)

    handleMessage layout msg
        | Just i3Msg <- fromMessage msg = case i3Msg of
            SetSplitH           -> pure $ Just layout { nextSplit = SplitH }
            SetSplitV           -> pure $ Just layout { nextSplit = SplitV }
            FocusParent         -> pure $ Just layout { parentDepth = parentDepth layout + 1 }
            FocusChild          -> pure $ Just layout { parentDepth = max 0 (parentDepth layout - 1) }
            ToggleTabbed        -> withFocusedTree (toggleTabbedAt layout)
            ResizeDir dir delta -> mapFocusedTree (\w -> resizeDirAt w dir delta)
            MoveDir dir delta   -> mapFocusedTree (\w -> moveDirAt w dir delta)
        | Just rMsg <- fromMessage msg = case rMsg of
            XLayout.Shrink -> mapFocusedTree (\w -> resizeAt w (-0.05))
            XLayout.Expand -> mapFocusedTree (\w -> resizeAt w 0.05)
        | otherwise = pure Nothing
      where
        withFocusedTree f = do
            focused <- gets (W.peek . windowset)
            pure $ case (focused, tree layout) of
                (Just w, Just t) -> f w t
                _                -> Nothing
        mapFocusedTree f = withFocusedTree (\w t -> Just layout { tree = Just (f w t) })

    description _ = "I3Tree"

-- ---------------------------------------------------------------------------
-- Tree zipper and ancestor navigation

-- | One enclosing container above the focused subtree: its mode, weights,
-- the focused child's index, reversed siblings before it, and siblings after it.
data Crumb a = Crumb ContainerMode [Double] Int [ITree a] [ITree a]

-- | Collapse single-child containers when building a container node.
mkContainer :: ContainerMode -> [Double] -> [ITree a] -> ITree a
mkContainer _ _ [c] = c
mkContainer mode ws cs = Container mode ws cs

-- | Focus the leftmost leaf matching a window, recording enclosing containers
-- from nearest parent outward to the root.
zipToWindow :: Eq a => a -> ITree a -> Maybe (ITree a, [Crumb a])
zipToWindow w = go []
  where
    go crumbs leaf@(Leaf x)
        | w == x    = Just (leaf, crumbs)
        | otherwise = Nothing
    go crumbs (Container mode weights children) = search 0 [] children
      where
        search _ _ [] = Nothing
        search i before (c : after) =
            case go (Crumb mode weights i before after : crumbs) c of
                Just found -> Just found
                Nothing    -> search (i + 1) (c : before) after

rebuildNode :: ITree a -> Crumb a -> ITree a
rebuildNode child (Crumb mode weights _ before after) =
    Container mode weights (reverse before ++ child : after)

zipToRoot :: ITree a -> [Crumb a] -> ITree a
zipToRoot = foldl rebuildNode

-- | Walk upward from a focused leaf, applying the first matching ancestor edit
-- and rebuilding the tree to the root.
editAncestor :: (Int -> ITree a -> Maybe (ITree a)) -> (ITree a, [Crumb a]) -> Maybe (ITree a)
editAncestor _ (_, []) = Nothing
editAncestor f (sub, crumb@(Crumb _ _ idx _ _) : rest) =
    let node = rebuildNode sub crumb
    in case f idx node of
        Just node' -> Just (zipToRoot node' rest)
        Nothing    -> editAncestor f (node, rest)

-- ---------------------------------------------------------------------------
-- Tree queries and basic edits

-- | Keep only leaves satisfying @keep@, collapsing single-child containers.
-- Returns 'Nothing' if no leaves remain.
pruneWindows :: (a -> Bool) -> ITree a -> Maybe (ITree a)
pruneWindows keep (Leaf x)
    | keep x    = Just (Leaf x)
    | otherwise = Nothing
pruneWindows keep (Container mode weights children) =
    case [(wt, c') | (wt, c) <- zip weights children, Just c' <- [pruneWindows keep c]] of
        []   -> Nothing
        kept -> let (ws', cs') = unzip kept in Just (mkContainer mode ws' cs')

-- | Remove a window from the tree. Returns 'Nothing' if the tree becomes
-- empty. Collapses single-child containers.
removeWindow :: Eq a => a -> ITree a -> Maybe (ITree a)
removeWindow w = pruneWindows (/= w)

-- | Insert window @new@ next to @target@ using @dir@ as split direction.
-- The target leaf is replaced with a container holding both windows.
insertAt :: Eq a => a -> a -> SplitDir -> ITree a -> ITree a
insertAt new target dir (Leaf x)
    | x == target = Container (Split dir) [1.0, 1.0] [Leaf x, Leaf new]
    | otherwise   = Leaf x
insertAt new target dir (Container mode weights children) =
    Container mode weights (map (insertAt new target dir) children)

-- | Toggle the container at @parentDepth@ above the focused leaf between
-- tabbed and split mode, resetting @parentDepth@ to 0.
toggleTabbedAt :: Eq a => I3Layout a -> a -> ITree a -> Maybe (I3Layout a)
toggleTabbedAt layout focused t = do
    (leaf, crumbs) <- zipToWindow focused t
    -- Clamp before adding the step from the leaf to its parent, even
    -- when a saved layout requested the largest representable depth.
    let depth = min (length crumbs) (parentDepth layout)
        (up, rest) = splitAt (depth + 1) crumbs
        t' = zipToRoot (toggleMode (nextSplit layout) (zipToRoot leaf up)) rest
    pure layout { tree = Just t', parentDepth = 0 }

-- | Toggle a container between tabbed and split mode.
toggleMode :: SplitDir -> ITree a -> ITree a
toggleMode _   (Container (Split _) ws cs) = Container Tabbed ws cs
toggleMode dir (Container Tabbed ws cs)    = Container (Split dir) ws cs
toggleMode _   t                           = t

-- ---------------------------------------------------------------------------
-- Resize and directional move

-- | Adjust the weight of the focused window's slot in its parent container.
resizeAt :: Eq a => a -> Double -> ITree a -> ITree a
resizeAt focused delta t = fromMaybe t $
    zipToWindow focused t >>= editAncestor (\idx node -> Just (adjustWeight idx delta node))

-- | Directional resize: walk up from the focused window to find the nearest
-- ancestor container with the given split direction, then adjust the focused
-- subtree's weight in that container.
resizeDirAt :: Eq a => a -> SplitDir -> Double -> ITree a -> ITree a
resizeDirAt focused dir delta t = fromMaybe t $
    zipToWindow focused t >>= editAncestor step
  where
    step idx node@(Container (Split d) _ _)
        | d == dir = Just (adjustWeight idx delta node)
    step _ _ = Nothing

-- | Adjust the weight at a given child index within a container.
adjustWeight :: Int -> Double -> ITree a -> ITree a
adjustWeight idx delta (Container mode weights children) =
    Container mode (updateAt idx (\w -> max 0.1 (w + delta)) weights) children
adjustWeight _ _ t = t

-- | Move the focused window in a direction within the tree.
-- Walk up from the focused leaf to find the nearest container with matching
-- split direction, then move the window to the adjacent position.
-- If the target is a leaf, swap. If the target is a container, move into it.
-- If no matching container exists, force-change the root orientation
-- (like i3's @ws_force_orientation@).
moveDirAt :: Eq a => a -> SplitDir -> Int -> ITree a -> ITree a
moveDirAt focused dir delta t = case zipToWindow focused t of
    Nothing -> t
    Just focus ->
        let result = fromMaybe t (editAncestor (moveChild focused dir delta) focus)
        in if result == t then forceOrient focused dir delta t else result

-- | When no container with matching orientation exists, force-change
-- the root orientation (i3's @ws_force_orientation@). Extracts the focused
-- window from the tree and places it adjacent under a new root with
-- the move direction's split.
--
-- @H[A, B*]@ + move down → @V[A, B*]@
-- @H[A, B*, C]@ + move down → @V[H[A, C], B*]@
forceOrient :: Eq a => a -> SplitDir -> Int -> ITree a -> ITree a
forceOrient focused dir delta t@(Container (Split d) _ _)
    | d /= dir = case removeWindow focused t of
        Nothing -> t  -- focused is the only window
        Just t' ->
            let cs = if delta > 0 then [t', Leaf focused] else [Leaf focused, t']
            in flatten (Container (Split dir) [1.0, 1.0] cs)
    | otherwise = t  -- same orientation, already at edge
forceOrient _ _ _ t = t

-- | Move a window between two child positions within a container.
--
-- Four cases, matching i3 behaviour:
--
-- 1. Direct child + leaf target  → swap the two children
-- 2. Direct child + container target → remove leaf, insert into target at near edge
-- 3. Nested child + leaf target  → extract leaf from subtree, insert adjacent to target
-- 4. Nested child + container target → extract leaf from subtree, insert into target
moveChild :: Eq a => a -> SplitDir -> Int -> Int -> ITree a -> Maybe (ITree a)
moveChild focused dir delta srcIdx node@(Container mode@(Split axis) weights children)
    | axis == dir, tgtIdx >= 0
    , src:_ <- drop srcIdx children
    , tgt:_ <- drop tgtIdx children = Just $ case (src, tgt) of
        (Leaf s, Leaf _) | s == focused ->
            Container mode weights (replaceAt srcIdx tgt (replaceAt tgtIdx src children))
        (Leaf s, Container _ _ _) | s == focused ->
            mkContainer mode
                (removeAt srcIdx weights)
                (removeAt srcIdx (replaceAt tgtIdx (insertNearEdge tgt) children))
        _ -> case removeWindow focused src of
            Nothing -> node
            Just src' -> case tgt of
                Leaf _ ->
                    let insertIdx = if delta > 0 then tgtIdx else tgtIdx + 1
                    in Container mode
                        (insertAtIdx insertIdx 1.0 weights)
                        (insertAtIdx insertIdx (Leaf focused) (replaceAt srcIdx src' children))
                Container _ _ _ ->
                    Container mode weights
                        (replaceAt srcIdx src' (replaceAt tgtIdx (insertNearEdge tgt) children))
  where
    tgtIdx = srcIdx + delta
    insertNearEdge (Container tMode tWeights tChildren)
        | delta > 0 = Container tMode (1.0 : tWeights) (Leaf focused : tChildren)
        | otherwise = Container tMode (tWeights ++ [1.0]) (tChildren ++ [Leaf focused])
    insertNearEdge leaf = leaf
moveChild _ _ _ _ _ = Nothing

updateAt :: Int -> (a -> a) -> [a] -> [a]
updateAt _ _ [] = []
updateAt 0 f (x:xs) = f x : xs
updateAt i f (x:xs)
    | i > 0     = x : updateAt (i - 1) f xs
    | otherwise = x : xs

replaceAt :: Int -> a -> [a] -> [a]
replaceAt i x = updateAt i (const x)

removeAt :: Int -> [a] -> [a]
removeAt i xs = take i xs ++ drop (i + 1) xs

insertAtIdx :: Int -> a -> [a] -> [a]
insertAtIdx i x xs = take i xs ++ [x] ++ drop i xs

-- ---------------------------------------------------------------------------
-- Tree flattening (i3's tree_flatten)

-- | Flatten redundant nesting in the tree. Merges children whose container
-- mode matches their parent's mode, and collapses single-child containers.
-- Called after every layout pass to prevent phantom groups from accumulating.
--
-- Example: @V[A, V[B, C]]@ becomes @V[A, B, C]@.
flatten :: ITree a -> ITree a
flatten (Leaf w) = Leaf w
flatten (Container mode weights children) =
    uncurry (mkContainer mode) $ foldMap promote (zip weights (map flatten children))
  where
    promote (w, Container childMode childWs childCs)
        | mode == childMode =
            let total = sum childWs
                scale = if total > 0 then w / total else 1
            in (map (* scale) childWs, childCs)
    promote (w, c) = ([w], [c])

-- ---------------------------------------------------------------------------
-- Reconciliation

-- | Reconcile the stored tree with the current 'Stack'. Removes windows
-- that no longer exist, inserts new windows at the focused position.
reconcile :: Ord a => Maybe (ITree a) -> SplitDir -> W.Stack a -> ITree a
reconcile Nothing splitDir stack =
    let ws = W.integrate stack
    in mkContainer (Split splitDir) (replicate (length ws) 1.0) (map Leaf ws)
reconcile (Just t) splitDir stack =
    let stackWins = W.integrate stack
        stackSet  = Set.fromList stackWins
        treeSet   = Set.fromList (toList t)
        new       = filter (`Set.notMember` treeSet) stackWins
        mt1       = if treeSet `Set.isSubsetOf` stackSet
                    then Just t
                    else pruneWindows (`Set.member` stackSet) t
    in case mt1 of
        Nothing -> reconcile Nothing splitDir stack
        Just t1
            | null new  -> t1
            | otherwise ->
                -- W.insertUp focuses the new window (not yet in the tree), so
                -- fall back to the previously focused window (head of down/up),
                -- then the first remaining window in the tree.
                let focused = W.focus stack
                    candidates = focused : maybeToList (listToMaybe (W.down stack ++ W.up stack))
                    target = fromMaybe focused $
                        find (`elem` t1) candidates
                        <|> listToMaybe (toList t1)
                in foldl (\tr w -> insertAt w target splitDir tr) t1 new

-- ---------------------------------------------------------------------------
-- Rendering

-- | Render the tree into (window, rectangle) pairs.
--
-- For tabbed containers, non-focused children show only their titlebar
-- (a strip of @barH@ pixels). The focused child fills the remaining space.
-- This creates a stacked-titlebar effect using macOS native titlebars.
renderTree :: Eq a => a -> Double -> ITree a -> Rectangle -> [(a, Rectangle)]
renderTree _ _ (Leaf w) rect = [(w, rect)]
renderTree focused barH (Container (Split dir) weights children) rect =
    concat (zipWith (renderTree focused barH) children (splitProportionally dir weights rect))
renderTree focused barH (Container Tabbed _weights children) rect =
    let focusIdx = fromMaybe 0 (findIndex (elem focused) children)
    in case splitAt focusIdx children of
        (before, focusChild : after)
            | barH <= 0 ->
                concatMap (\c -> renderTree focused barH c rect) (before ++ after ++ [focusChild])
            | otherwise ->
                let nonFocused = before ++ after
                    headerH = barH * fromIntegral (length nonFocused)
                    barResults =
                        [ (w, rect { rect_y = rect_y rect + barH * fromIntegral j
                                   , rect_h = barH })
                        | (j, c) <- zip [0::Int ..] nonFocused
                        , w <- toList c
                        ]
                    focusRect = rect { rect_y = rect_y rect + headerH
                                     , rect_h = max barH (rect_h rect - headerH) }
                in barResults ++ renderTree focused barH focusChild focusRect
        _ -> []

-- | Divide a rectangle proportionally among children.
splitProportionally :: SplitDir -> [Double] -> Rectangle -> [Rectangle]
splitProportionally dir weights (Rectangle x y w h) =
    zipWith mkRect (scanl (+) 0 sizes) sizes
  where
    total = sum weights
    (spanLen, mkRect) = case dir of
        SplitH -> (w, \off sz -> Rectangle (x + off) y sz h)
        SplitV -> (h, \off sz -> Rectangle x (y + off) w sz)
    sizes = map (\wt -> spanLen * wt / total) weights
