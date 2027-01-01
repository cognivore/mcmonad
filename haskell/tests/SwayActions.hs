{-# LANGUAGE OverloadedStrings #-}

-- | Use the actual Sway keymap and display loop, without a desktop session.
-- The fake daemon uses Spotlight commands as labelled checkpoints.
module Main where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import qualified MCMonad as M
import qualified XMonad.StackSet as W

import Replay

main :: IO ()
main = replayWith config "sway actions" $ \brain -> do
    _ <- startWith brain [window 1, window 2, window 3]
    let marker :: Object -> Maybe Text
        marker = parseMaybe (.: "mode")
    commands <- through brain ((/= Nothing) . marker)
    unless (mapMaybe marker commands == ["passed"]) $
        fail ("Sway actions violated a checkpoint: " ++ show (mapMaybe marker commands))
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
    M.modify $ \s -> s { M.scratchpads = Map.fromList [("existing",second), ("hidden",third)] }
    M.toggleScratchpad "hidden" "true"
    expect "swap scratchpads" $ \s -> on "NSP" second (M.windowset s)
        && on "1" third (M.windowset s) && Map.lookup "existing" (M.scratchpadRects s) == Just grown
    M.toggleScratchpad "hidden" "true"
    expect "hide selected pad" (on "NSP" third . M.windowset)
    M.toggleScratchpad "existing" "true"
    expect "restore pad geometry" ((== Just grown) . rectangle second . M.windowset)
    M.setAffinity "2" (M.S 0)
    M.setAffinity "3" (M.S 1)
    M.cycleOnOutput M.Prev
    expect "wrap on output" ((== "2") . W.currentTag . M.windowset)
    M.cycleGlobal M.Next
    expect "global across outputs" ((== "3") . W.currentTag . M.windowset)
    key M.k1
    expect "numbered key" ((== "1") . W.currentTag . M.windowset)
    M.showSpotlight "passed"
