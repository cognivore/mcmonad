module MCMonad.Launcher (showWindowPicker, showSpotlight) where

import MCMonad.Core
import MCMonad.IPC (Command(..), sendCommand)

-- | Open the fuzzy window-search dropdown. The daemon owns the picker
-- UI; a selection returns as a 'MCMonad.IPC.MenuFocusWindow' event,
-- which reuses the menubar dropdown's focus-and-jump path.
showWindowPicker :: M ()
showWindowPicker = do
    conn <- asks connection
    io $ sendCommand conn ShowWindowPicker

-- | Open the Spotlight launcher in a given mode: @"command"@ (the command
-- runner + app launcher + voice), @"window"@ (fuzzy window search) or
-- @"new-window"@ (@"command"@ with a @!@ typed: one more window of an app, on
-- this workspace). The
-- daemon owns the UI and cycles modes on @Tab@; a window selection comes
-- back as a 'MCMonad.IPC.MenuFocusWindow' event (same focus-and-jump path
-- as 'showWindowPicker'), while app launch and timers are handled entirely
-- daemon-side.
showSpotlight :: String -> M ()
showSpotlight mode = do
    conn <- asks connection
    io $ sendCommand conn (ShowSpotlight mode)
