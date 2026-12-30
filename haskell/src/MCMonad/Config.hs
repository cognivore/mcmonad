module MCMonad.Config
    ( MConfig(..)
    , KeyCode, Modifiers
    , optionMask, commandMask, shiftMask, controlMask
    , defaultConfig, defaultKeys
    , defaultAffinity, xmonadClassic
    ) where

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Bits ((.|.))

import MCMonad.Core
import MCMonad.Config.Keys
import MCMonad.Debug (toggleDebugOverlays)
import MCMonad.Launcher (showSpotlight)
import qualified MCMonad.Palinchron as Palinchron
import MCMonad.Runtime.Operations (jumpToActiveWindow)
import MCMonad.System (spawn)
import MCMonad.Runtime.Config

-- | The full desktop adds the personal and keypad layers to workspaces 1–9.
defaultConfig :: MConfig Layout
defaultConfig = minimalConfig
    { terminal     = "/Applications/Ghostty.app/Contents/MacOS/ghostty"
    , mcWorkspaces = mcWorkspaces minimalConfig ++ Palinchron.workspaceNames
    , mcKeys       = defaultKeys
    , affinity     = defaultAffinity
    , ocrIndex     = True
    }

-- | The default affinity: @a@ belongs to the tertiary screen, @o@ to the
-- secondary, and 7 8 9 0 are split between them — 7 8 tertiary, 9 0
-- secondary; with only one of those screens attached 9 0 go there and
-- 7 8 to the primary. Everything else belongs to the primary screen.
defaultAffinity :: [AffinityRule]
defaultAffinity =
    [ Pin Tertiary  ["a"]
    , Pin Secondary ["o"]
    , SplitAcross [Tertiary, Secondary] ["7", "8", "9", "0"]
    ]

-- | Keep the order of overrides even when a user changes the modifier.
-- The picker and follow-active-window chords are fixed across configurations.
defaultKeys :: MConfig Layout -> Map (Modifiers, KeyCode) (M ())
defaultKeys conf = Map.unions [Palinchron.workspaceKeys m, desktop, tilingKeys conf]
  where
    m = modMask conf
    desktop = Map.fromList
        [ ((m .|. shiftMask, kReturn), spawn (terminal conf))
        , ((m .|. controlMask, kD), toggleDebugOverlays)
        , ((optionMask, kP), showSpotlight "command")
        , ((optionMask .|. shiftMask, kP), showSpotlight "window")
        , ((controlMask .|. optionMask, kP), showSpotlight "new-window")
        , ((optionMask .|. commandMask .|. shiftMask, kJ), jumpToActiveWindow)
        ]
