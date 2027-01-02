{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | A hidden window that cannot be parked reports its frame every time it
-- is asked to be, as a window in native fullscreen does. This replays the
-- reports and checks that asking stops, and that the window is parked
-- again once there is a reason to.
module Main where

import Control.Monad (replicateM_, unless, void)
import Data.Aeson
import Data.Text (Text)

import MCMonad (Full(..), Layout(..), MConfig(..), WindowRef(..), appName, defaultConfig, doShift, (=?), (-->))
import MCMonad.Operations (maxParkRetries)
import Replay

main :: IO ()
main = replayCases (test True True) [test True False, test False True, test False False]
  where
    test warp ffm =
        ( "park retry with warp=" ++ show warp ++ ", follow=" ++ show ffm
        , defaultConfig
            { layoutHook = Layout Full
            , mouseWarping = warp, focusFollowsMouse = ffm
            , manageHook = appName =? Just "background" --> doShift "3" }
        , replay warp ffm )

data Effect = Hide [WindowRef] | Warp Double Double | Cmd Text deriving (Show, Eq)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> o .: "cmd" >>= \case
        "hide-windows" -> Hide <$> o .: "windows"
        "warp-mouse" -> Warp <$> o .: "x" <*> o .: "y"
        cmd -> pure (Cmd cmd)

replay :: Bool -> Bool -> Brain -> IO ()
replay warp ffm brain = do
    let pass = void (through brain (== Cmd "set-overlay-state"))
        -- The windows parked so far, as soon as the brain has read every
        -- event sent before this.
        parked = do
            event brain "menu-toggle-debug" []
            effects <- through brain (== Cmd "set-debug-overlays")
            pure [ ids | Hide ids <- effects ]
        reportOnScreen wid = event brain "window-frame-changed" ["windowId" .= (wid :: Int), "frame" .= screenFrame]
        expect what wanted = do
            hides <- parked
            unless (hides == wanted) $
                fail (what ++ ": expected " ++ show wanted ++ ", the daemon was asked to hide " ++ show hides)
        create :: Int -> Int -> IO ()
        create w p = event brain "window-created" ["windowId" .= w, "pid" .= p, "frame" .= screenFrame] >> pass
        view tag = event brain "menu-view-workspace" ["tag" .= (tag :: Text)] >> pass
        background wid pid = ["windowId" .= (wid :: Int), "pid" .= (pid :: Int)
                             , "frame" .= screenFrame, "appName" .= ("background" :: Text)]
    -- Both arrivals bypass the visible workspace. The startup pass and
    -- the live hook must each park the arriving window exactly once.
    opened <- startWith brain [object (background 40 400)]
    let initial = [ids | o <- opened, Success (Hide ids) <- [fromJSON (Object o)]]
    event brain "window-created" (background 41 401)
    expect "Direct placement on a hidden workspace" [[WindowRef 41 401, WindowRef 40 400]]
    unless (initial == [[WindowRef 40 400]]) $
        fail ("No visible tiles at startup. Expected window 40 to be parked once, got " ++ show initial)
    event brain "window-destroyed" ["windowId" .= (40 :: Int)]
    pass
    view "r1"
    create 42 402
    replicateM_ 100 (reportOnScreen 41)
    expect "A hidden window reporting itself on screen" (replicate maxParkRetries [WindowRef 41 401])
    -- Full leaves 42 on the same workspace as 43, but parks it. Even
    -- after the daemon's watch ends, a fresh frame can reveal a bounce.
    create 43 402
    reportOnScreen 43
    expect "The tile selected by Full" []
    replicateM_ 100 (reportOnScreen 42)
    expect "A Full sibling reporting itself on screen"
        (replicate maxParkRetries [WindowRef 41 401, WindowRef 42 402])
    event brain "menu-view-workspace" ["tag" .= ("2" :: Text)]
    hides <- parked
    unless (any (WindowRef 41 401 `elem`) hides) $
        fail ("Switching workspace should park it again. The daemon was asked to hide " ++ show hides)
    -- The same screens reported again is what an active Space change is.
    -- Even on an empty workspace it parks every hidden window once, before
    -- the overlay snapshot, with no trailing duplicate hide.
    let kind :: Effect -> Text
        kind (Hide _) = "hide-windows"
        kind (Warp _ _) = "warp-mouse"
        kind (Cmd c) = c
    event brain "screens-changed" ["screens" .= [screenInfo]]
    spaceEffects <- through brain (== Cmd "set-overlay-state")
    let spaceHides = [ids | Hide ids <- spaceEffects]
    unless (map kind spaceEffects == ["hide-windows", "set-workspace-indicator", "set-overlay-state"]
            && length spaceHides == 1
            && all (\w -> all (w `elem`) spaceHides) [WindowRef 41 401, WindowRef 42 402, WindowRef 43 402]) $
        fail ("An empty-workspace screens report should park every hidden window once before overlay. Saw "
              ++ show spaceEffects)
    expect "No duplicate hide after empty-workspace rescreen" []
    -- With Full omitting 42 on the active workspace and 41 hidden on "3",
    -- a Space change emits one combined hide in canonical layout order.
    event brain "menu-view-workspace" ["tag" .= ("r1" :: Text)]
    local <- through brain (== Cmd "reveal")
    unless ([(u,v) | Warp u v <- local] == [(600,400) | warp]) $
        fail ("Expected warping on a single screen only when enabled. Saw " ++ show local)
    event brain "screens-changed" ["screens" .= [screenInfo]]
    fullEffects <- through brain (== Cmd "set-overlay-state")
    unless (fullEffects == [ Cmd "set-frames"
                           , Hide [WindowRef 41 401, WindowRef 42 402]
                           , Cmd "set-workspace-indicator"
                           , Cmd "set-overlay-state" ]) $
        fail ("Expected one combined hide in layout order on rescreen, got " ++ show fullEffects)
    expect "No duplicate hide after Full-layout rescreen" []
    -- Adding and unplugging the focused second display parks the orphaned
    -- workspace once without warping or changing focus.
    let secondary = object
            [ "screenId" .= (1 :: Int), "role" .= ("secondary" :: Text)
            , "frame" .= object ["x" .= (1200 :: Int), "y" .= (0 :: Int)
                                , "w" .= (1200 :: Int), "h" .= (800 :: Int)] ]
    event brain "screens-changed" ["screens" .= [screenInfo, secondary]]
    void (through brain (== Cmd "set-overlay-state"))
    let visit :: Text -> Double -> IO ()
        visit tag x = do
            event brain "menu-view-workspace" ["tag" .= tag]
            effects <- through brain (== Cmd "reveal")
            let warps = [(u,v) | Warp u v <- effects]
                wanted = [(x,400) | warp || ffm]
            unless (warps == wanted) $
                fail ("Expected pointer moves " ++ show wanted ++ " for "
                      ++ show tag ++ ". Observed " ++ show effects)
    visit "o" 1800   -- empty, so use the centre of its screen
    create 44 404
    visit "r1" 600   -- occupied, so use the planned frame
    visit "o" 1800
    event brain "screens-changed" ["screens" .= [screenInfo]]
    unplugEffects <- through brain (== Cmd "set-overlay-state")
    unless (unplugEffects == [ Cmd "set-frames"
                             , Hide [WindowRef 44 404, WindowRef 41 401, WindowRef 42 402]
                             , Cmd "set-workspace-indicator"
                             , Cmd "set-overlay-state" ]) $
        fail ("Unplugging a screen should park orphaned and hidden windows once without focus/warp. Got "
              ++ show unplugEffects)
    expect "No duplicate hide after monitor unplug" []
    putStrLn "Park retry replay passed: a window that will not park is left until something changes."
