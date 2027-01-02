{-# LANGUAGE OverloadedStrings #-}

-- | Use the actual Sway keymap and display loop, without a desktop session.
-- The fake daemon uses Spotlight commands as labelled checkpoints.
module Main where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.Map.Strict as Map
import Data.List (isSubsequenceOf)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import qualified MCMonad as M
import qualified XMonad.Layout as X
import qualified XMonad.StackSet as W

import Replay

main :: IO ()
main = replayWith config "sway actions" $ \brain -> do
    _ <- startWith brain [window 1, window 2, window 3]
    let marker :: Object -> Maybe Text
        marker = parseMaybe (.: "mode")
    -- Drain the complete hook even on failure. Stopping while it is
    -- still writing frames can mask the failed checkpoint with EPIPE.
    commands <- through brain ((== Just "passed") . marker)
    unless (mapMaybe marker commands == ["swap", "swapped", "passed"]) $
        fail ("Sway actions violated a checkpoint: " ++ show (mapMaybe marker commands))
    let swap = takeWhile ((/= Just "swapped") . marker) $
            dropWhile ((/= Just "swap") . marker) commands
        snapshots = length [() | o <- swap, parseMaybe (.: "cmd") o == Just ("set-overlay-state" :: Text)]
    unless (snapshots == 1) $
        fail ("Expected one layout for the pad swap, saw " ++ show snapshots)
    let tags = [tag | o <- commands
                    , parseMaybe (.: "cmd") o == Just ("set-workspace-indicator" :: Text)
                    , Just tag <- [parseMaybe (.: "tag") o]]
    unless (["1 †", "1"] `isSubsequenceOf` (tags :: [Text])) $
        fail ("The indicator must enter and leave resize mode on workspace 1. Observed " ++ show tags)
  where
    window :: Int -> Value
    window wid = object ["windowId" .= wid, "pid" .= (42 :: Int), "frame" .= screenFrame]

config :: M.MConfig M.Layout
config = M.withSway M.defaultConfig
    { M.mcWorkspaces = ["1", "2", "3", "NSP"]
    , M.startupHook = checkActions
    }

checkActions :: M.M ()
checkActions = do
    let first = M.WindowRef 1 42
        second = M.WindowRef 2 42
        third = M.WindowRef 3 42
        key code = case Map.lookup (M.modMask config, code) (M.mcKeys config config) of
            Nothing -> M.showSpotlight ("missing key " ++ show code)
            Just action -> action
        expect label predicate = do
            ok <- M.gets predicate
            unless ok (M.showSpotlight label)
        on tag w ws = W.findTag w ws == Just tag
        focused w ws = W.peek ws == Just w
        rectangle w = Map.lookup w . W.floating
        frame x = M.Rectangle x 0 100 100
    M.windows (W.focusWindow first . W.shiftWin "NSP" third)
    checkContainers first second third
    -- A closer neighbour that isn't on screen must be skipped.
    M.modify $ \s -> s { M.windowRects = Map.fromList
        [(first,frame 0), (second,frame 500), (third,frame 100)] }
    key M.kL
    expect "right skips hidden" (focused second . M.windowset)
    key M.kSpace
    key M.kR
    key M.kH
    key M.kJ
    key M.kEscape
    expect "resize mode exits" ((== "default") . M.inputMode)
    let grown = W.RationalRect 0.1 0.1 (0.8 - toRational (0.05 :: Double))
                                       (0.8 + toRational (0.05 :: Double))
    expect "floating axes" ((== Just grown) . rectangle second . M.windowset)
    let small = W.RationalRect 0.3 0.3 0.4 0.4
    M.windows (W.float first small)
    M.modify $ \s -> s { M.scratchpads = Map.fromList
        [("other", first), ("existing", second), ("hidden", third)] }
    M.showSpotlight "swap"
    M.toggleScratchpad "hidden" "true"
    M.showSpotlight "swapped"
    expect "swap scratchpads" $ \s ->
        all (\w -> on "NSP" w (M.windowset s)) [first, second]
        && focused third (M.windowset s)
        && M.scratchpadRects s == Map.fromList [("other",small), ("existing",grown)]
    M.toggleScratchpad "hidden" "true"
    expect "hide selected pad" (on "NSP" third . M.windowset)
    M.toggleScratchpad "existing" "true"
    expect "restore pad geometry" ((== Just grown) . rectangle second . M.windowset)
    M.windows (W.focusWindow second . W.shiftWin "1" first)
    M.toggleScratchpad "other" "true"
    expect "hiding another pad preserves focus" $ \s ->
        on "NSP" first (M.windowset s) && focused second (M.windowset s)
    M.setAffinity "2" (M.S 0)
    M.setAffinity "3" (M.S 1)
    M.cycleOnOutput M.Prev
    expect "wrap on output" ((== "2") . W.currentTag . M.windowset)
    M.cycleGlobal M.Next
    expect "global across outputs" ((== "3") . W.currentTag . M.windowset)
    key M.k1
    expect "numbered key" ((== "1") . W.currentTag . M.windowset)
    M.showSpotlight "passed"

-- Keep a vertical split under a horizontal one. Each edit starts with the
-- same focus, but the appropriate container depends on the message.
checkContainers :: M.WindowRef -> M.WindowRef -> M.WindowRef -> M.M ()
checkContainers first second third = do
    let row = M.Split M.SplitH
        column = M.Split M.SplitV
        children = [M.Leaf first, M.Leaf second]
        left = M.Container column [1,1] children
        outer = [left, M.Leaf third]
        root = M.Container row [1,1] outer
        layout = M.I3Layout (Just root) M.SplitH 0 28
        check label initial message expected = do
            result <- M.handleMessage initial (M.someMessage message)
            unless ((result >>= M.tree) == Just expected && fmap M.parentDepth result == Just 0) $
                M.showSpotlight label
    check "resize ancestor" layout (M.ResizeDir M.SplitH 0.25) (M.Container row [1.25,1] outer)
    check "resize parent" layout (M.ResizeDir M.SplitV (-1))
        (M.Container row [1,1] [M.Container column [0.1,1] children, M.Leaf third])
    check "switch siblings" layout (M.MoveDir M.SplitV 1)
        (M.Container row [1,1] [M.Container column [1,1] (reverse children), M.Leaf third])
    check "tab parent" layout M.ToggleTabbed
        (M.Container row [1,1] [M.Container M.Tabbed [1,1] children, M.Leaf third])
    check "tab root" layout { M.parentDepth = 1 } M.ToggleTabbed (M.Container M.Tabbed [1,1] outer)
    check "cap parent selection" layout { M.parentDepth = maxBound } M.ToggleTabbed
        (M.Container M.Tabbed [1,1] outer)
    check "legacy negative depth" layout { M.parentDepth = -1 } M.ToggleTabbed root
    let atEnd = M.Container M.Tabbed [2,3] [M.Leaf second, M.Leaf first]
        right = M.Container row [4,5] [M.Leaf third, atEnd]
        nested = layout { M.tree = Just right }
    check "resize last tile in tabbed parent" nested X.Shrink
        (M.Container row [4,5] [M.Leaf third, M.Container M.Tabbed [2,2.95] [M.Leaf second, M.Leaf first]])
    check "resize last branch through tabbed parent" nested (M.ResizeDir M.SplitH 0.25)
        (M.Container row [4,5.25] [M.Leaf third, atEnd])
    check "ignore absent split" nested (M.ResizeDir M.SplitV 0.25) right
    check "leave singleton alone" layout { M.tree = Just (M.Leaf first) } M.ToggleTabbed (M.Leaf first)
    let stack = W.Stack first [] [third]
    (tiles, next) <- M.doLayout layout (M.Rectangle 0 0 800 600) stack
    unless (tiles == [(first, M.Rectangle 0 0 400 600), (third, M.Rectangle 400 0 400 600)]
            && (next >>= M.tree) == Just (M.Container row [1,1] [M.Leaf first, M.Leaf third])) $
        M.showSpotlight "collapse after removal"
