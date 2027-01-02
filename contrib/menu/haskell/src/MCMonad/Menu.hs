module MCMonad.Menu (menuEvent, pushIndicator) where

import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC
import MCMonad.Runtime.Operations (focusWindowAnywhere, revealing, viewWorkspace)

menuEvent :: Event -> Maybe (M ())
menuEvent (MenuFocusWindow wid pid) = Just $ revealing $ focusWindowAnywhere (WindowRef wid pid)
menuEvent (MenuViewWorkspace tag) = Just $ revealing $ viewWorkspace tag
menuEvent _ = Nothing

pushIndicator :: M ()
pushIndicator = do
    tag <- gets (W.currentTag . windowset)
    mode <- gets inputMode
    let indicator = tag ++ if mode == "default" then "" else " \x2020"
    sendToCore (SetWorkspaceIndicator indicator)
