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

import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Config.Keys
import MCMonad.Debug (toggleDebugOverlays)
import MCMonad.Operations (windows, spawn, jumpToActiveWindow, showSpotlight, viewWorkspace)
import MCMonad.Runtime.Config

-- | Sensible default configuration.
--
-- Terminal: ghostty. Mod key: option. Workspaces: the full 62-workspace
-- "palinchron" set — 1-9, the personal layer (@0@ and the letter workspaces),
-- and 40 colour workspaces (see the 'letterWorkspaces' / 'palinchronWorkspaces'
-- section below). Default manage hook floats dialogs and fixed-size windows.
-- Default keybindings follow xmonad conventions (see 'defaultKeys').
defaultConfig :: MConfig Layout
defaultConfig = minimalConfig
    { terminal           = "/Applications/Ghostty.app/Contents/MacOS/ghostty"
    , mcWorkspaces       = map show [1 :: Int .. 9]
                        ++ ["0"]
                        ++ map fst letterWorkspaces
                        ++ palinchronWorkspaces
    , mcKeys             = defaultKeys
    , affinity           = defaultAffinity
    , ocrIndex           = True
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

-- ---------------------------------------------------------------------------
-- Palinchron-style workspaces
--
-- Beyond 1-9 the default ships the full 62-workspace "palinchron" set:
--   * the personal layer  — "0" plus the letter workspaces a z x c v b y u i o
--     n m, bound Opt+<key> to view and Opt+Shift+<key> to move; and
--   * 40 colour workspaces — 4 firmware "layers" × 10 numpad keys, painted in
--     12 LED colours (3 per layer, one per numpad column) and named
--     <colourPrefix><digit> ("r0" "g2" "o3" "b0" "f6" "m9" …).
--
-- The colour layer pairs with the Keychron Q0 + palinchron firmware (a single
-- layer key selects the layer), but every workspace is reachable on a plain
-- numpad by holding the layer's modifier combo and pressing the digit:
--
--                 View            Move
--   L1 (r/g/m)    ⌘⌥⌃⇧ (Hyper)    ⌘⌥⌃
--   L2 (b/f/a)    ⌘⌥⇧             ⌘⌥
--   L3 (y/c/w)    ⌘⌃⇧             ⌘⌃
--   L4 (p/o/t)    ⌥⌃⇧             ⌥⌃
--
-- This mirrors palinchron's Palinchron.Palette / Palinchron.Encoding so the two
-- agree on names + modifier encoding (mcmonad can't import palinchron — it
-- depends on mcmonad).

-- | The personal letter workspaces and the key that views each.
letterWorkspaces :: [(String, KeyCode)]
letterWorkspaces =
    [ ("a", kA), ("z", kZ), ("x", kX), ("c", kC), ("v", kV), ("b", kB)
    , ("y", kY), ("u", kU), ("i", kI), ("o", kO), ("n", kN), ("m", kM) ]

-- | Colour prefix for a (layer 0..3, numpad-column 0..2) cell.
palinchronColour :: Int -> Int -> Char
palinchronColour layer col = case (layer, col) of
    (0, 0) -> 'r'
    (0, 1) -> 'g'
    (0, _) -> 'm'
    (1, 0) -> 'b'
    (1, 1) -> 'f'
    (1, _) -> 'a'
    (2, 0) -> 'y'
    (2, 1) -> 'c'
    (2, _) -> 'w'
    (_, 0) -> 'p'
    (_, 1) -> 'o'
    (_, _) -> 't'

-- | Numpad column of a digit: {0,1,4,7}->0, {2,5,8}->1, {3,6,9}->2.
palinchronColumn :: Int -> Int
palinchronColumn d
    | d `elem` [2, 5, 8] = 1
    | d `elem` [3, 6, 9] = 2
    | otherwise          = 0

-- | Colour-workspace name for a (layer, digit), e.g. (0,3) -> "m3".
palinchronWorkspace :: Int -> Int -> String
palinchronWorkspace layer d = palinchronColour layer (palinchronColumn d) : show d

-- | All 40 colour workspaces, in (layer, digit) order.
palinchronWorkspaces :: [String]
palinchronWorkspaces =
    [ palinchronWorkspace layer d | layer <- [0 .. 3], d <- [0 .. 9] ]

-- | Keypad keycode for a digit 0..9.
keypadKey :: Int -> KeyCode
keypadKey d =
    [ kKeypad0, kKeypad1, kKeypad2, kKeypad3, kKeypad4
    , kKeypad5, kKeypad6, kKeypad7, kKeypad8, kKeypad9 ] !! d

-- | Modifier set for a (layer, isView). Move drops the Shift bit (per palinchron).
palinchronMods :: Int -> Bool -> Modifiers
palinchronMods layer isView =
    base .|. (if isView then shiftMask else 0)
  where
    base = case layer of
        0 -> commandMask .|. optionMask .|. controlMask
        1 -> commandMask .|. optionMask
        2 -> commandMask .|. controlMask
        _ -> optionMask  .|. controlMask

-- ---------------------------------------------------------------------------
-- Default keybindings (xmonad conventions)

-- | Default keybindings, matching xmonad conventions.
defaultKeys :: MConfig Layout -> Map (Modifiers, KeyCode) (M ())
defaultKeys conf = Map.union extras (tilingKeys conf)
  where
    m = modMask conf
    extras = Map.fromList $
        [ ((m .|. shiftMask, kReturn), spawn (terminal conf))

        -- Debug overlays (off by default; menubar dropdown also toggles this).
        -- The overlay draws a coloured border + (workspace, wid, pid, app,
        -- title) label around every tracked window, and a red DEFIED tag
        -- when the actual frame disagrees with the most-recent SetFrames.
        , ((m .|. controlMask, kD), toggleDebugOverlays)

        -- Spotlight launcher + "follow the active window". Independent of
        -- 'modMask' (deliberately not 'm').
        --
        -- Opt+P: open the Spotlight launcher in command-runner mode — type
        -- "timer" (then minutes) or "timer 15 check on agents" to set a
        -- countdown that lives in the menu bar, or an app name ("chrome",
        -- "librewolf") to launch it. A mic button (or ⌘L) drives voice input.
        --
        -- Opt+Shift+P: open the same launcher in window-search mode ("I lost
        -- Google Chrome" → type "chr" → Enter). Tab cycles modes either way.
        --
        -- Ctrl+Opt+P: the same as Opt+P with a "!" already typed. "!chrome" opens
        -- one more Chrome window on the current workspace, where "chrome" goes to
        -- a window it already has.
        --
        -- Opt+Cmd+Shift+J: jump to the workspace where the *currently active*
        -- window lives. Click a Dock icon, then press this to follow the app
        -- onto its (possibly off-screen) workspace. Keeps the Command in its
        -- triad so it can't be hit by accident.
        , ((optionMask, kP), showSpotlight "command")
        , ((optionMask .|. shiftMask, kP), showSpotlight "window")
        , ((controlMask .|. optionMask, kP), showSpotlight "new-window")
        , ((optionMask .|. commandMask .|. shiftMask, kJ), jumpToActiveWindow)

        ]
        ++
        -- Personal layer: "0" and the letter workspaces. Opt+<key> views,
        -- Opt+Shift+<key> moves the focused window — except Opt+Shift+C, which
        -- stays "kill" (above), so workspace "c" is view-only.
        [ ((mask, key), act)
        | (ws, key)    <- ("0", k0) : letterWorkspaces
        , (act, mask)  <- (viewWorkspace ws, m)
                        : [ (windows (W.shift ws), m .|. shiftMask) | ws /= "c" ]
        ]
        ++
        -- Palinchron colour workspaces: 40 numpad-palette workspaces, each reached
        -- by its layer's modifier combo + the numpad digit (View navigates, Move
        -- sends the focused window). Ergonomic with the Keychron Q0 firmware.
        [ ((palinchronMods layer isView, keypadKey d), act)
        | layer          <- [0 .. 3]
        , d              <- [0 .. 9]
        , let ws          = palinchronWorkspace layer d
        , (isView, act)  <- [(True, viewWorkspace ws), (False, windows (W.shift ws))]
        ]
