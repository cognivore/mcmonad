-- | A workspace belongs to a display role. Swapping workspaces, moving
-- focus and reassigning screens all use the same role resolution.
module MCMonad.Kernel.Affinity
    ( ScreenRole(..), roleName, parseRole, AffinityRule(..), ViewMode(..)
    , resolveAffinity, splitChunks, screenForRole
    , viewOn, placeForRoles, viewByRole, focusByRole
    , updateAffinities, visibleAffinities, reassignScreens, visibleRoles
    ) where

import Control.Applicative ((<|>))
import Data.List (find)
import qualified Data.List as List
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe, maybeToList)
import qualified Data.Set as Set
import qualified XMonad.StackSet as W

import MCMonad.Kernel.Types (ScreenId)

-- | What a screen is /for/. Assigned per display by mcmonad-core (from the
-- arrangement, or by the user in the launcher); the brain sees the role
-- next to each screen's geometry and never left or right.
data ScreenRole
    = Primary
    | Secondary
    | Tertiary
    | AuxPrimary
    | AuxSecondary
    | AuxTertiary
    deriving (Eq, Ord, Show, Read, Enum, Bounded)

-- | Wire spelling, shared with mcmonad-core.
roleName :: ScreenRole -> String
roleName Primary      = "primary"
roleName Secondary    = "secondary"
roleName Tertiary     = "tertiary"
roleName AuxPrimary   = "aux-primary"
roleName AuxSecondary = "aux-secondary"
roleName AuxTertiary  = "aux-tertiary"

parseRole :: String -> Maybe ScreenRole
parseRole s = case [ r | r <- [minBound .. maxBound], roleName r == s ] of
    (r:_) -> Just r
    []    -> Nothing

-- | One line of an affinity configuration.
data AffinityRule
    = Pin ScreenRole [String]
      -- ^ These workspaces belong to this role; to 'Primary' while its
      -- screen is not attached.
    | SplitAcross [ScreenRole] [String]
      -- ^ These workspaces are cut into as many contiguous chunks as
      -- there are roles and dealt out in order; with only some roles
      -- attached the /last/ chunks take the attached roles and the
      -- earlier chunks return to 'Primary'.
    deriving (Eq, Show)

-- | How a workspace is viewed.
data ViewMode
    = Affine   -- ^ On its role's screen, focus following (the default).
    | Classic  -- ^ xmonad's greedy view: onto the screen the user is on.
    deriving (Eq, Show)

-- | The role a workspace belongs to right now, given which roles are
-- attached. The first rule naming the workspace decides; none means
-- 'Primary'.
--
-- 'Pin': the role while attached, 'Primary' otherwise. 'SplitAcross': the
-- workspaces are cut into as many contiguous chunks as there are roles
-- and dealt out in order; with only some roles attached the /last/ chunks
-- take the attached roles (in order) and the earlier chunks return to
-- 'Primary'. So @SplitAcross [Tertiary, Secondary] ["7","8","9","0"]@ sends 7 8
-- to Tertiary and 9 0 to Secondary with both attached, 9 0 to whichever
-- one is attached and 7 8 to Primary with one, everything to Primary
-- with none.
resolveAffinity :: [AffinityRule] -> Set.Set ScreenRole -> String -> ScreenRole
resolveAffinity rules present tag =
    fromMaybe Primary (listToMaybe (mapMaybe match rules))
  where
    match (Pin role tags)
        | tag `elem` tags = Just (if role `Set.member` present then role else Primary)
    match (SplitAcross roles tags)
        | tag `elem` tags =
            let chunks   = splitChunks (length roles) tags
                attached = filter (`Set.member` present) roles
                targets  = replicate (length chunks - length attached) Primary ++ attached
            in listToMaybe [ target | (chunk, target) <- zip chunks targets, tag `elem` chunk ]
    match _ = Nothing

-- | Cut a list into @n@ contiguous chunks, as even as possible, the
-- earlier chunks taking any remainder. @n <= 1@ is one chunk.
splitChunks :: Int -> [a] -> [[a]]
splitChunks n xs
    | n <= 1    = [xs]
    | otherwise = go n xs
  where
    (width, extra) = length xs `divMod` n
    go k ys
        | k <= 1    = [ys]
        | otherwise =
            let size = if n - k < extra then width + 1 else width
                (chunk, rest) = splitAt size ys
            in chunk : go (k - 1) rest

-- | The screen currently carrying a role, if any.
screenForRole :: Map.Map ScreenId ScreenRole -> ScreenRole -> Maybe ScreenId
screenForRole roles role =
    listToMaybe [ sid | (sid, r) <- Map.toList roles, r == role ]

-- ---------------------------------------------------------------------------
-- StackSet operations

-- | Show @tag@ on screen @sid@ and focus that screen, the Sway way. A
-- hidden workspace replaces whatever the screen showed (that becomes
-- hidden); a workspace already on the screen is just focused; one visible
-- on another screen is moved here, the displaced workspace taking the
-- screen it left. A screen that does not exist means a plain 'W.view'.
viewOn :: (Eq i, Eq sid) => sid -> i -> W.StackSet i l a sid sd -> W.StackSet i l a sid sd
viewOn sid tag ws = case W.lookupWorkspace sid ws of
    Nothing -> W.view tag ws
    Just there
        | there == tag -> W.view tag ws
        | otherwise    -> W.greedyView tag (W.view there ws)

-- | Give every non-'Primary' screen a workspace that belongs to its role,
-- unless it already shows one: the workspace last shown on that role if
-- it is hidden, else the first hidden workspace (in @order@) the rules
-- send there, else one of its workspaces stranded on another screen. The
-- screen the user is on is never touched, and focus stays where it was.
-- A screen with no workspace of its own keeps what it has (overflow: some
-- workspace must be shown). Run after every view, after screens come or
-- go, and at startup.
placeForRoles
    :: [AffinityRule]
    -> Map.Map ScreenId ScreenRole      -- ^ role of every attached screen
    -> Map.Map ScreenRole String        -- ^ workspace last shown per role
    -> [String]                         -- ^ workspace tags in config order
    -> W.StackSet String l a ScreenId sd
    -> W.StackSet String l a ScreenId sd
placeForRoles rules roles lastOn order ws0 =
    W.view currentTag (List.foldl' place ws0 targets)
  where
    present    = Set.fromList (Map.elems roles)
    resolved   = resolveAffinity rules present
    currentSid = W.screen (W.current ws0)
    currentTag = W.tag (W.workspace (W.current ws0))
    targets    = [ (sid, role) | (sid, role) <- Map.toList roles
                 , role /= Primary, sid /= currentSid ]

    place ws (sid, role) = case W.lookupWorkspace sid ws of
        Nothing -> ws
        Just showing
            | resolved showing == role -> ws
            | otherwise -> maybe ws (\tag -> viewOn sid tag ws) (candidate ws sid role)

    candidate ws sid role =
        let hiddenTags  = map W.tag (W.hidden ws)
            hiddenMates = [ t | t <- maybeToList (Map.lookup role lastOn) ++ order
                              , t `elem` hiddenTags, resolved t == role ]
            strayMates  = [ t | s <- W.screens ws
                              , W.screen s /= sid, W.screen s /= currentSid
                              , let t = W.tag (W.workspace s), resolved t == role ]
        in listToMaybe (hiddenMates ++ strayMates)

-- | Show @tag@ on the screen its role owns (the primary screen when that
-- role is not attached, the current screen when no screen has a role), move
-- focus there, then tidy the other screens with 'placeForRoles'. This is the
-- one way a workspace comes on screen in 'Affine' mode, whether a hotkey
-- asked for the workspace or a focus change asked for a window on it.
viewByRole
    :: [AffinityRule]
    -> Map.Map ScreenId ScreenRole
    -> Map.Map ScreenRole String
    -> [String]
    -> String
    -> W.StackSet String l a ScreenId sd
    -> W.StackSet String l a ScreenId sd
viewByRole rules roles lastOn order tag ws =
    placeForRoles rules roles lastOn order (viewOn target tag ws)
  where
    role   = resolveAffinity rules (Set.fromList (Map.elems roles)) tag
    target = fromMaybe (W.screen (W.current ws))
                       (screenForRole roles role <|> screenForRole roles Primary)

-- | Focus a managed window wherever it lives. A window already on a screen
-- is focused in place. A window on a hidden workspace brings that workspace
-- up with 'viewByRole', so it appears on its role's screen and never on
-- whichever screen happened to be current ('W.focusWindow' alone would
-- do the latter). An unmanaged window changes nothing.
focusByRole
    :: Eq a
    => [AffinityRule]
    -> Map.Map ScreenId ScreenRole
    -> Map.Map ScreenRole String
    -> [String]
    -> a
    -> W.StackSet String l a ScreenId sd
    -> W.StackSet String l a ScreenId sd
focusByRole rules roles lastOn order w ws = case W.findTag w ws of
    Nothing -> ws
    Just tag
        | tag `elem` map (W.tag . W.workspace) (W.screens ws) -> W.focusWindow w ws
        | otherwise -> W.focusWindow w (viewByRole rules roles lastOn order tag ws)

-- | Record current workspace-to-screen associations. Visible workspaces
-- get their screen recorded; hidden workspaces retain their previous affinity.
updateAffinities :: Ord i => W.StackSet i l a sid sd -> Map.Map i sid -> Map.Map i sid
updateAffinities ws existing =
    Map.union (visibleAffinities ws) existing

-- | The screen each currently visible workspace is shown on.
visibleAffinities :: Ord i => W.StackSet i l a sid sd -> Map.Map i sid
visibleAffinities ws = Map.fromList
    [ (W.tag (W.workspace scr), W.screen scr)
    | scr <- W.screens ws
    ]

-- | Remember where to put each attached role's workspace when its screen returns.
visibleRoles :: Map.Map ScreenId ScreenRole -> W.StackSet String l a ScreenId sd
             -> Map.Map ScreenRole String
visibleRoles roles ws = Map.fromList
    [ (role, W.tag (W.workspace scr))
    | scr <- W.screens ws, Just role <- [Map.lookup (W.screen scr) roles] ]

-- | The pure half of 'rescreen': map the new @(ScreenId, ScreenDetail)@
-- list onto the existing workspaces. 'Nothing' for an empty report
-- or a repeated screen id, either of which would lose a unique owner.
--
-- Generic over the workspace/window types so the properties can drive
-- it directly.
reassignScreens
    :: (Eq i, Eq sid, Ord sid)
    => [(sid, sd)]
    -> W.StackSet i l a sid sd
    -> Maybe (W.StackSet i l a sid sd)
reassignScreens newDetails ws
    | Set.size liveSids /= length newDetails = Nothing
    | otherwise = case assigned of
        []           -> Nothing
        (firstScr:_) ->
            let newCurrent = case find ((== oldCurrentSid) . W.screen) assigned of
                    Just scr -> scr
                    Nothing  -> firstScr   -- focused monitor was unplugged
            in Just ws { W.current = newCurrent
                       , W.visible = filter ((/= W.screen newCurrent) . W.screen)
                                            assigned
                       , W.hidden  = newHidden
                       }
  where
    liveSids      = Set.fromList (map fst newDetails)
    oldScreens    = W.screens ws
    oldCurrentSid = W.screen (W.current ws)
    heldBySid     = Map.fromList [ (W.screen s, W.workspace s) | s <- oldScreens ]

    -- Workspaces whose monitor disappeared, then the hidden pool.
    -- Orphans first: they were on a screen a moment ago, so they are the
    -- better candidates for a newly-appeared one.
    orphans = [ W.workspace s | s <- oldScreens
              , not (W.screen s `Set.member` liveSids) ]
    pool    = orphans ++ W.hidden ws

    -- Walk the new screen list, giving each id back its own workspace
    -- where possible and drawing from the pool otherwise.
    (assigned, newHidden) = assign newDetails pool
    assign []               leftover = ([], leftover)
    assign ((sid, sd):rest) leftover =
        case Map.lookup sid heldBySid of
            Just wsp ->
                let (done, rest') = assign rest leftover
                in (W.Screen wsp sid sd : done, rest')
            Nothing -> case leftover of
                (wsp:leftover') ->
                    let (done, rest') = assign rest leftover'
                    in (W.Screen wsp sid sd : done, rest')
                [] -> assign rest []   -- no workspace to spare
