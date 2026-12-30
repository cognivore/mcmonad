module MCMonad.Menu (menuEvent, pushIndicator) where

import Control.Monad (when)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC
import MCMonad.Runtime.Operations (focusWindowAnywhere, revealing, viewWorkspace)

menuEvent :: Event -> Maybe (M ())
menuEvent (MenuFocusWindow wid pid) = Just $ do
    let w = WindowRef wid pid
    known <- gets (W.member w . windowset)
    when known $ revealing $ focusWindowAnywhere w
menuEvent (MenuViewWorkspace tag) = Just $ do
    known <- gets (any ((== tag) . W.tag) . W.workspaces . windowset)
    when known $ revealing $ viewWorkspace tag
menuEvent _ = Nothing

pushIndicator :: M ()
pushIndicator = do
    tag <- gets (W.currentTag . windowset)
    mode <- gets inputMode
    let indicator = tag ++ if mode == "default" then "" else " \x2020"
    withConnection $ \conn -> io $ sendCommand conn (SetWorkspaceIndicator indicator)
