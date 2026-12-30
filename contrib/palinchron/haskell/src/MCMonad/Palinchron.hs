-- | Keys and workspace names for the personal layer and Keychron Q0.
module MCMonad.Palinchron (workspaceNames, workspaceKeys) where

import Data.Bits ((.|.))
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified XMonad.StackSet as W

import MCMonad.Config.Keys
import MCMonad.Core (M)
import MCMonad.Runtime.Config (Modifiers, commandMask, controlMask, optionMask, shiftMask)
import MCMonad.Runtime.Operations (viewWorkspace, windows)

personal :: [(String, KeyCode)]
personal =
    [ ("0", k0), ("a", kA), ("z", kZ), ("x", kX), ("c", kC), ("v", kV), ("b", kB)
    , ("y", kY), ("u", kU), ("i", kI), ("o", kO), ("n", kN), ("m", kM) ]

-- Each firmware layer uses a fixed move chord and three LED columns.
-- The wide zero key belongs to the left column.
data Layer = Layer Modifiers Char Char Char

layers :: [Layer]
layers =
    [ Layer (commandMask .|. optionMask .|. controlMask) 'r' 'g' 'm'
    , Layer (commandMask .|. optionMask)                 'b' 'f' 'a'
    , Layer (commandMask .|. controlMask)                'y' 'c' 'w'
    , Layer (optionMask  .|. controlMask)                'p' 'o' 't'
    ]

palette :: [(String, KeyCode, Modifiers)]
palette = do
    Layer move left middle right <- layers
    (colour, digit, key) <-
        [ (left, '0', kKeypad0)
        , (left, '1', kKeypad1), (middle, '2', kKeypad2), (right, '3', kKeypad3)
        , (left, '4', kKeypad4), (middle, '5', kKeypad5), (right, '6', kKeypad6)
        , (left, '7', kKeypad7), (middle, '8', kKeypad8), (right, '9', kKeypad9)
        ]
    pure ([colour, digit], key, move)

workspaceNames :: [String]
workspaceNames = map fst personal ++ [tag | (tag, _, _) <- palette]

workspaceKeys :: Modifiers -> Map (Modifiers, KeyCode) (M ())
workspaceKeys modifier = Map.fromList (letters ++ colours)
  where
    -- Shift-C stays reserved for closing the focused window.
    letters =
        [ ((mask, key), action)
        | (tag, key) <- personal
        , (mask, action) <- (modifier, viewWorkspace tag)
            : [(modifier .|. shiftMask, windows (W.shift tag)) | tag /= "c"]
        ]
    colours =
        [ ((mask, key), action)
        | (tag, key, move) <- palette
        , (mask, action) <- [(move .|. shiftMask, viewWorkspace tag), (move, windows (W.shift tag))]
        ]
