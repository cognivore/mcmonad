-- | Sway-compatible behaviour for mcmonad.
--
-- This module provides the 'withSway' combinator, which transforms an
-- 'MConfig' into one with Sway/i3-compatible behaviour:
--
-- * Workspaces remember which screen they belong to (learnedAffinity).
-- * Switching to a workspace on another screen moves focus there
--   instead of pulling the workspace (like Sway, unlike xmonad).
-- * The layout is an i3-style binary tree of splits (not Tall/Full).
-- * @mod-b@\/@mod-v@ set split direction, @mod-t@ toggles tabbed.
-- * @mod-r@ enters resize mode (h\/j\/k\/l resize directionally).
-- * @mod-w@ toggles sticky (window follows across workspaces).
-- * Named scratchpads for quake-style toggle windows.
--
-- Without 'withSway', mcmonad behaves exactly like xmonad.
-- With it, mcmonad behaves like Sway.
--
-- @
-- main = mcmonad (withSway defaultConfig)
-- @
module MCMonad.Sway
    ( -- * The combinator
      withSway
      -- * Affinity-aware workspace switching
    , affinityView
    , affinityShift
      -- * Per-output cycling
    , cycleOnOutput
    , cycleGlobal
      -- * Direction
    , Direction(..)
      -- * Directional focus
    , Direction2D(..)
    , focusDir
      -- * Input modes
    , enterMode
    , exitMode
    , modeAction
      -- * Sticky windows
    , toggleSticky
      -- * Named scratchpads
    , toggleScratchpad
      -- * Directional window movement
    , moveDir
      -- * Floating resize
    , resizeOrFloat
      -- * Affinity helpers
    , getAffinity
    , setAffinity
    , clearAffinity
      -- * Pure helpers (exported for testing and advanced configs)
    , viewOnScreen
    , findVisible
    ) where

import Control.Monad (forM_, unless, when)
import Data.Bits ((.|.))
import Data.List (find, sort)
import Data.List.NonEmpty (nonEmpty)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Runtime.Config (MConfig(..), Modifiers, shiftMask)
import MCMonad.Config.Keys
import MCMonad.Layout.I3Tree (I3Layout(..), I3Msg(..), SplitDir(..))
import MCMonad.IPC (sendCommand, Command(..))
import MCMonad.Runtime.Operations (windows, sendMessage, kill, withFocused)
import MCMonad.System (spawn, restart)

-- ---------------------------------------------------------------------------
-- The combinator

-- | Transform an mcmonad config into one with Sway-compatible behaviour.
--
-- This replaces the layout with an i3-style tree layout and the keybindings
-- with learnedAffinity-aware, Sway-style bindings. Without this combinator,
-- mcmonad behaves exactly like xmonad. With it, mcmonad behaves like Sway.
--
-- @manageHook@, @startupHook@, @logHook@, @terminal@, and all other fields
-- are passed through unchanged.
withSway :: MConfig Layout -> MConfig Layout
withSway cfg = cfg
    { layoutHook = swayLayout
    , mcKeys     = swayKeys
    }

-- | The default Sway layout: an i3-style tree with horizontal initial split.
-- Titlebar height defaults to 28px for macOS tabbed stacking.
swayLayout :: Layout WindowRef
swayLayout = Layout (I3Layout Nothing SplitH 0 28.0)

-- ---------------------------------------------------------------------------
-- Sway-style keybindings

-- | Keybinding generator for Sway mode. Uses 'affinityView' instead of
-- 'W.greedyView', adds split/tabbed/parent bindings, per-output cycling,
-- resize mode, sticky toggle, and scratchpad support.
swayKeys :: MConfig Layout -> Map (Modifiers, KeyCode) (M ())
swayKeys conf = Map.fromList $
    concatMap directionKeys [(kH, DirLeft), (kJ, DirDown), (kK, DirUp), (kL, DirRight)]
    ++
    [ ((m, kReturn), modeAction "resize" exitMode (spawn (terminal conf)))

    -- Kill / restart
    , ((m .|. shiftMask, kQ),      kill)
    , ((m .|. shiftMask, kR),      restart)

    -- Resize mode toggle
    , ((m, kR),                    modeAction "resize" exitMode (enterMode "resize"))
    , ((m, kEscape),               exitMode)

    -- i3/Sway tree operations
    , ((m, kB), sendMessage SetSplitH)     -- next split horizontal
    , ((m, kV), sendMessage SetSplitV)     -- next split vertical
    , ((m, kT), sendMessage ToggleTabbed)  -- toggle tabbed/split
    , ((m, kA), sendMessage FocusParent)   -- focus parent container

    -- Fullscreen and regular floating share the same return to tiling.
    , ((m, kF), toggleFloat (W.RationalRect 0 0 1 1))
    , ((m, kSpace), toggleFloat defaultFloat)

    -- Sticky toggle (window follows across workspace switches)
    , ((m, kW), toggleSticky)

    -- Per-output workspace cycling (Sway's prev_on_output / next_on_output)
    , ((m, kComma),                    cycleOnOutput Prev)
    , ((m, kSemicolon),                cycleOnOutput Next)
    , ((m .|. shiftMask, kComma),      cycleGlobal Prev)
    , ((m .|. shiftMask, kSemicolon),  cycleGlobal Next)
    ]
    ++
    concatMap workspaceKeys (zip (mcWorkspaces conf) [k1, k2, k3, k4, k5, k6, k7, k8, k9])
  where
    m = modMask conf
    workspaceKeys (tag, key) =
        [ ((m, key), affinityView tag)
        , ((m .|. shiftMask, key), affinityShift tag)
        ]
    directionKeys (key, dir) =
        let (axis, sign) = motion dir
            resize = resizeOrFloat axis (fromIntegral sign * 0.05)
        in [ ((m, key), modeAction "resize" resize (focusDir dir))
           , ((m .|. shiftMask, key), moveDir dir)
           ]

defaultFloat :: W.RationalRect
defaultFloat = W.RationalRect 0.1 0.1 0.8 0.8

toggleFloat :: W.RationalRect -> M ()
toggleFloat rect = withFocused $ \w -> windows $ \ws ->
    if Map.member w (W.floating ws) then W.sink w ws else W.float w rect ws

-- ---------------------------------------------------------------------------
-- Input modes

-- | Enter a named input mode (e.g. \"resize\").
-- On macOS, mode keys still require the modifier (global hotkeys cannot
-- capture bare keystrokes without blocking all typing).
enterMode :: String -> M ()
enterMode mode = do
    modify $ \s -> s { inputMode = mode }
    refreshModeIndicator

-- | Return to the default input mode.
exitMode :: M ()
exitMode = enterMode "default"

-- | Update the workspace indicator to reflect the current input mode.
-- Shows a dagger (†) when in a non-default mode.
refreshModeIndicator :: M ()
refreshModeIndicator = do
    tag <- gets (W.currentTag . windowset)
    mode <- gets inputMode
    let indicator = tag ++ if mode == "default" then "" else " \x2020"
    withConnection $ \conn ->
        io $ sendCommand conn (SetWorkspaceIndicator indicator)

-- | Run different actions depending on the current input mode.
-- @modeAction \"resize\" resizeAction defaultAction@ runs @resizeAction@
-- when in resize mode, @defaultAction@ otherwise.
modeAction :: String -> M () -> M () -> M ()
modeAction modeName modeAct defaultAct = do
    mode <- gets inputMode
    if mode == modeName then modeAct else defaultAct

-- | Resize the focused window. If floating, adjust its RationalRect directly
-- (grow/shrink the right or bottom edge). If tiled, send ResizeDir to the
-- i3 tree layout. Matches i3/Sway resize mode behaviour.
resizeOrFloat :: SplitDir -> Double -> M ()
resizeOrFloat dir delta = withFocused $ \w -> do
    ws <- gets windowset
    let grow size = max 0.05 (size + toRational delta)
    case Map.lookup w (W.floating ws) of
        Just (W.RationalRect x y width height) -> windows $ W.float w $ case dir of
            SplitH -> W.RationalRect x y (grow width) height
            SplitV -> W.RationalRect x y width (grow height)
        Nothing -> sendMessage (ResizeDir dir delta)

-- | Move the focused window in the given direction within the i3 tree.
-- Matches i3/Sway's @move left\/right\/up\/down@.
moveDir :: Direction2D -> M ()
moveDir = sendMessage . uncurry MoveDir . motion

motion :: Direction2D -> (SplitDir, Int)
motion DirLeft  = (SplitH, -1)
motion DirRight = (SplitH, 1)
motion DirUp    = (SplitV, -1)
motion DirDown  = (SplitV, 1)

-- ---------------------------------------------------------------------------
-- Sticky windows

-- | Toggle sticky status for the focused window. Sticky windows stay
-- visible on their screen across workspace switches (Sway's @sticky toggle@).
--
-- Sticky requires floating (same as Sway/i3). If the window is tiled,
-- it is auto-floated when made sticky. Focus is preserved across
-- workspace switches for sticky windows.
toggleSticky :: M ()
toggleSticky = withFocused $ \w -> do
    s <- gets sticky
    if Set.member w s
        then modify $ \st -> st { sticky = Set.delete w (sticky st) }
        else do
            -- Sticky requires floating — auto-float if tiled
            ws <- gets windowset
            unless (Map.member w (W.floating ws)) $ windows (W.float w defaultFloat)
            modify $ \st -> st { sticky = Set.insert w (sticky st) }

-- ---------------------------------------------------------------------------
-- Named scratchpads

-- | Toggle a named scratchpad window. If the scratchpad exists and is on
-- the current workspace, hide it. If it exists elsewhere, bring it to the
-- current workspace and float it. If it doesn't exist, spawn @cmd@ and
-- register the next window created as this scratchpad.
--
-- This gives quake-style dropdown behaviour:
--
-- @
-- toggleScratchpad \"terminal\" \"kitty\"
-- toggleScratchpad \"notes\" \"kitty -e nvim ~\/Notes\"
-- @
toggleScratchpad :: String -> String -> M ()
toggleScratchpad name cmd = do
    pads <- gets scratchpads
    ws <- gets windowset
    let start = do
            modify $ \s -> s { pendingScratchpad = Just name }
            spawn cmd
        here w = W.findTag w ws == Just (W.currentTag ws)
    case Map.lookup name pads of
        Nothing -> start
        Just w | not (W.member w ws) -> do
            modify $ \s -> s { scratchpads = Map.delete name pads
                             , scratchpadRects = Map.delete name (scratchpadRects s) }
            start
        Just w | here w -> hideScratchpad name w
        Just w -> do
            forM_ (Map.toList pads) $ \(other, pad) ->
                when (other /= name && here pad) (hideScratchpad other pad)
            rect <- gets (Map.findWithDefault initial name . scratchpadRects)
            windows $ \current -> W.float w rect (W.shiftWin (W.currentTag current) w current)
  where
    initial = W.RationalRect 0.1 0.05 0.8 0.6

-- Save each pad's actual geometry before moving it off screen.
hideScratchpad :: String -> WindowRef -> M ()
hideScratchpad name w = do
    rect <- gets (Map.lookup w . W.floating . windowset)
    forM_ rect $ \r -> modify $ \s ->
        s { scratchpadRects = Map.insert name r (scratchpadRects s) }
    windows (W.shift "NSP" . W.focusWindow w)

-- ---------------------------------------------------------------------------
-- Affinity-aware workspace switching

-- | Switch to workspace @tag@, respecting screen learnedAffinity.
--
-- Behaviour (matches Sway):
--
--   * If @tag@ is already the current workspace: no-op.
--   * If @tag@ is visible on another screen: move focus to that screen
--     (do NOT swap workspaces -- uses 'W.view', not 'W.greedyView').
--   * If @tag@ is hidden and has a recorded learnedAffinity for screen S:
--       - If S is the current screen: show @tag@ here (normal 'W.view').
--       - If S is a different visible screen: show @tag@ on S, move focus to S.
--       - If S is not present (monitor unplugged): show @tag@ on current screen.
--   * If @tag@ is hidden with no learnedAffinity: show on current screen.
affinityView :: String -> M ()
affinityView tag = do
    ws <- gets windowset
    aff <- gets learnedAffinity
    when (tag /= W.currentTag ws) $ windows $ case Map.lookup tag aff of
        Just sid | Nothing <- findVisible tag ws
                 , sid `elem` map W.screen (W.visible ws) -> viewOnScreen sid tag
        _ -> W.view tag

-- | Shift the focused window to workspace @tag@, without changing focus.
-- Affinity update happens automatically via 'updateAffinities' in 'windows'.
affinityShift :: String -> M ()
affinityShift tag = windows (W.shift tag)

-- ---------------------------------------------------------------------------
-- Per-output workspace cycling

-- | Cycling direction.
data Direction = Prev | Next deriving (Eq, Show)

-- | Cycle through workspaces affiliated with the current output.
-- Matches Sway's @workspace prev_on_output@ / @workspace next_on_output@.
cycleOnOutput :: Direction -> M ()
cycleOnOutput dir = do
    sid <- gets (W.screen . W.current . windowset)
    aff <- gets learnedAffinity
    cycleThrough dir (\tag -> Map.lookup tag aff == Just sid)

-- | Cycle through all workspaces (any output).
cycleGlobal :: Direction -> M ()
cycleGlobal dir = cycleThrough dir (const True)

cycleThrough :: Direction -> (String -> Bool) -> M ()
cycleThrough dir include = withWindowSet $ \ws -> do
    let tags = sort (filter include (map W.tag (W.workspaces ws)))
    forM_ (findNext dir (W.currentTag ws) tags) affinityView

-- | Find the next (or previous) tag in a list, wrapping around.
findNext :: Direction -> String -> [String] -> Maybe String
findNext _ _ []  = Nothing
findNext _ _ [_] = Nothing  -- only one entry, nowhere to go
findNext dir current tags@(first : _) =
    let ring = case dir of
            Next -> tags
            Prev -> reverse tags
    in case dropWhile (/= current) (ring ++ take 1 ring) of
        _ : adjacent : _ -> Just adjacent
        _ -> Just first

-- ---------------------------------------------------------------------------
-- Affinity helpers

-- | Get the learnedAffinity map.
getAffinity :: M (Map String ScreenId)
getAffinity = gets learnedAffinity

-- | Set learnedAffinity for a single workspace.
setAffinity :: String -> ScreenId -> M ()
setAffinity tag sid =
    modify $ \s -> s { learnedAffinity = Map.insert tag sid (learnedAffinity s) }

-- | Clear learnedAffinity for a workspace (it will appear on whatever screen is current).
clearAffinity :: String -> M ()
clearAffinity tag =
    modify $ \s -> s { learnedAffinity = Map.delete tag (learnedAffinity s) }

-- ---------------------------------------------------------------------------
-- Directional focus (spatial navigation)

-- | Spatial direction for focus/move operations.
data Direction2D = DirLeft | DirRight | DirUp | DirDown
    deriving (Eq, Show)

-- | Move focus to the nearest window in the given direction.
-- Uses window rectangles from the last layout pass for spatial navigation.
-- This is the core of i3/Sway's h\/j\/k\/l directional focus.
-- Only considers windows on visible workspaces (excludes hidden scratchpads
-- on NSP and other hidden workspaces).
focusDir :: Direction2D -> M ()
focusDir dir = withFocused $ \focused -> do
    rects <- gets windowRects
    visible <- gets (Set.fromList . visibleScreenWindows . windowset)
    forM_ (Map.lookup focused rects) $ \frame -> do
        let origin = rectCenter frame
            candidates =
                [ (rectDist origin centre, w)
                | (w, r) <- Map.toList rects, Set.member w visible
                , let centre = rectCenter r
                , inDirection dir origin centre
                ]
        -- Break distance ties by WindowRef, as in ascending map order.
        forM_ (nonEmpty candidates) $ \choices ->
            windows (W.focusWindow (snd (minimum choices)))

rectCenter :: Rectangle -> (Double, Double)
rectCenter (Rectangle x y w h) = (x + w / 2, y + h / 2)

inDirection :: Direction2D -> (Double, Double) -> (Double, Double) -> Bool
inDirection DirLeft  (fx, _) (cx, _) = cx < fx
inDirection DirRight (fx, _) (cx, _) = cx > fx
inDirection DirUp    (_, fy) (_, cy) = cy < fy
inDirection DirDown  (_, fy) (_, cy) = cy > fy

rectDist :: (Double, Double) -> (Double, Double) -> Double
rectDist (x1, y1) (x2, y2) = (x2 - x1) ** 2 + (y2 - y1) ** 2

-- ---------------------------------------------------------------------------
-- Pure helpers

-- | Find a workspace in the visible list by tag.
findVisible :: Eq i => i -> W.StackSet i l a sid sd -> Maybe (W.Screen i l a sid sd)
findVisible tag = find ((tag ==) . W.tag . W.workspace) . W.visible

-- | View a workspace on a specific screen, then focus that screen.
--
-- Two-step pure transformation: first focus the target screen (via
-- 'W.view' on its current workspace tag), then view the target workspace
-- (which replaces the now-current screen's workspace).
--
-- If the target workspace is already visible on a third screen, 'W.view'
-- moves focus there instead of pulling it -- this matches Sway's behaviour.
viewOnScreen :: (Eq sid, Eq i) => sid -> i -> W.StackSet i l a sid sd -> W.StackSet i l a sid sd
viewOnScreen sid tag ws =
    case W.lookupWorkspace sid ws of
        Nothing        -> ws  -- screen doesn't exist
        Just screenTag -> W.view tag (W.view screenTag ws)
