{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | A native float keeps the frame its application chose; every other
-- window has the one its layout gives it. This replays what blurs the two
-- (a float sunk, a float closed as a window opens, a tile that comes back
-- from native fullscreen looking like a popup) and checks what the daemon
-- is told.
module Main where

import Control.Monad (replicateM_, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.List (nub)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text (Text)

import Replay

main :: IO ()
main = replayMain "native float" replay

type Frame = (Int, Int, Int, Int)

data Effect = SetFrames [(Int, Frame)] | Cmd Text deriving (Show, Eq)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> o .: "cmd" >>= \case
        "set-frames" -> SetFrames <$> (o .: "frames" >>= mapM assignment)
        cmd -> pure (Cmd cmd)
      where
        assignment = withObject "assignment" $ \a ->
            (,) <$> a .: "windowId" <*> (a .: "frame" >>= rectangle)

rectangle :: Object -> Parser Frame
rectangle f = (,,,) <$> int "x" <*> int "y" <*> int "w" <*> int "h"
  where int key = round <$> (f .: key :: Parser Double)

-- | The hotkey id the brain registered for Option+T, sink.
sinkHotkey :: [Object] -> Maybe Int
sinkHotkey commands = listToMaybe
    [ i | specs <- mapMaybe (parseMaybe (.: "hotkeys")) commands, (i, code, mods) <- mapMaybe (parseMaybe spec) specs
        , code == tKey, mods == optionKey ]
  where
    spec s = (,,) <$> s .: "id" <*> s .: "keyCode" <*> s .: "modifiers"
    tKey = 0x11 :: Int
    optionKey = 0x0800 :: Int

replay :: Brain -> IO ()
replay brain = do
    started <- startEmpty brain
    sink <- maybe (fail "The brain registered no hotkey for Option+T.") pure (sinkHotkey started)
    let frameOf (x, y, w, h) = object ["x" .= x, "y" .= y, "w" .= w, "h" .= h]
        create :: Int -> Int -> Frame -> Bool -> IO ()
        create w p f canFullscreen = event brain "window-created"
            [ "windowId" .= w, "pid" .= p, "frame" .= frameOf f
            , "hasFullscreenButton" .= canFullscreen ]
        destroy w = event brain "window-destroyed" ["windowId" .= (w :: Int)]
        -- Every frame sent up to the end of the next layout pass.
        pass :: String -> IO [(Int, Frame)]
        pass what = do
            sent <- concat . mapMaybe (\case SetFrames fs -> Just fs; _ -> Nothing)
                        <$> through brain (== Cmd "set-overlay-state")
            let ids = map fst sent
            when (nub ids /= ids) $
                fail (what ++ ": a window was sent two frames in one pass: " ++ show sent)
            pure sent
        expect what wanted = do
            sent <- pass what
            unless (sent == wanted) $
                fail (what ++ ": expected " ++ show wanted ++ ", the daemon was sent " ++ show sent)
        -- Every frame sent up to the pass that first names the window.
        framesUntil w = do
            sent <- pass ("Waiting for window " ++ show w)
            if any ((== w) . fst) sent then pure sent else (sent ++) <$> framesUntil w
        view tag = event brain "menu-view-workspace" ["tag" .= (tag :: Text)]
        whole = (0, 0, 1200, 800)

    -- A popup is placed where its application put it, and comes back there.
    let popup = (300, 200, 400, 300)
    create 21 201 popup False
    expect "Opening a popup" [(21, popup)]

    -- Its position can still be in the parking corner after an AX miss.
    -- Fence the reply with an unrelated command, including when no retry
    -- should be due. A late refusal cannot override a click or settlement.
    let actual :: Frame
        actual = (1199, 799, 400, 300)
        verify owner wanted observed expected = do
            event brain "window-frame-defied"
                [ "windowId" .= (21 :: Int), "pid" .= (owner :: Int)
                , "want" .= frameOf (wanted :: Frame), "frame" .= frameOf (observed :: Frame) ]
            event brain "menu-toggle-debug" []
            sent <- mapMaybe (\case SetFrames fs -> Just fs; _ -> Nothing)
                    <$> through brain (== Cmd "set-debug-overlays")
            unless (sent == expected) $
                fail ("Expected popup recovery " ++ show expected ++ ", got " ++ show sent)
        miss = verify 201 popup actual
        returnAgain = do
            view "r1" >> expect "Parking the popup again" []
            view "1" >> expect "Restoring the popup again" [(21, popup)]
    -- A new native window has no outstanding move.
    miss []
    returnAgain
    verify 202 popup actual []
    verify 201 (301, 200, 400, 300) actual []
    replicateM_ 3 (miss [[(21, popup)]])
    miss []
    verify 201 popup popup []
    miss []
    returnAgain
    event brain "user-mouse-down" []
    miss []
    returnAgain
    let resized = (310, 210, 390, 285) :: Frame
    let changed rect = event brain "window-frame-changed"
            ["windowId" .= (21 :: Int), "frame" .= frameOf (rect :: Frame)]
        checkReturn rect = do
            view "r1" >> expect "Parking the resized popup" []
            view "1" >> expect "The app's own change survives the next return" [(21, rect)]
    -- Live notifications and delayed readbacks can arrive in either
    -- order. The application owns the visible window's new size.
    changed resized
    verify 201 popup resized []
    checkReturn resized
    verify 201 resized popup []
    changed popup
    checkReturn popup
    -- The readback can be the only indication the window has landed.
    verify 201 popup resized []
    miss []
    checkReturn resized

    -- Sunk, it is a tile like any other.
    event brain "hotkey-pressed" ["hotkeyId" .= sink]
    expect "Sinking a popup" [(21, whole)]
    view "r1" >> expect "Leaving a sunk popup" []
    view "1" >> expect "Returning to a sunk popup" [(21, whole)]
    destroy 21 >> void (pass "Closing a sunk popup")

    -- A popup that closes as its application opens a full window does not
    -- hand the window its place.
    create 31 301 popup False
    expect "Opening another popup" [(31, popup)]
    destroy 31 >> create 32 301 whole True
    sent <- framesUntil 32
    unless (sent == [(32, whole)]) $
        fail ("A window that replaced a popup should be tiled. The daemon was sent " ++ show sent)

    -- Two tiles. Going into native fullscreen, the second one is reported
    -- destroyed, and found again moments later looking like a window that
    -- cannot be made full screen. It is the same window, in the same slot.
    -- (Which slots those are is the layout's business.)
    create 33 303 whole True
    tiles <- pass "Opening a second window"
    unless (map fst tiles == [33, 32] && whole `notElem` map snd tiles) $
        fail ("Two windows should be tiled. The daemon was sent " ++ show tiles)
    let takenAndGivenBack what canFullscreen = do
            destroy 32
            expect (what ++ ", taken away") [(33, whole)]
            create 32 301 whole canFullscreen
            expect (what ++ ", given back") tiles
    takenAndGivenBack "Entering native fullscreen" False
    view "r1" >> expect "Leaving the fullscreen window's workspace" []
    view "1" >> expect "Returning to it" tiles
    takenAndGivenBack "Leaving native fullscreen" True

    -- A popup taken away and given back is still a popup, where it was.
    create 34 303 popup False
    expect "Opening a popup over tiles" (tiles ++ [(34, popup)])
    destroy 34 >> expect "A popup taken away" tiles
    create 34 303 whole True
    expect "A popup given back" (tiles ++ [(34, popup)])

    -- Ghostty occasionally starts with an enabled zoom button but no
    -- fullscreen button, even on the last adoption read. Its terminal
    -- belongs beside the other tile. Its panels still keep their frames.
    view "r1" >> expect "Leaving the tiles" []
    create 35 305 whole True
    expect "Opening a terminal" [(35, whole)]
    let panel bundle w role dialog fixed = event brain "window-created"
            [ "windowId" .= (w :: Int), "pid" .= (306 :: Int), "frame" .= frameOf popup
            , "bundleId" .= (bundle :: Text), "subrole" .= (role :: Text)
            , "isDialog" .= (dialog :: Bool), "isFixedSize" .= (fixed :: Bool)
            , "hasFullscreenButton" .= False ]
        ghostty = panel "com.mitchellh.ghostty"
        pair = zip [36,35] (map snd tiles)
    ghostty 36 "AXStandardWindow" False False
    expect "A second terminal without a fullscreen button" pair
    ghostty 37 "AXDialog" True False
    expect "A terminal dialog" (pair ++ [(37,popup)])
    ghostty 38 "AXStandardWindow" False True
    expect "A fixed-size terminal panel" (pair ++ [(38,popup)])
    ghostty 39 "AXFloatingWindow" False False
    expect "A floating terminal panel" (pair ++ [(39,popup)])
    panel "com.apple.systempreferences" 40 "AXStandardWindow" False False
    expect "System Settings without a fullscreen button" (pair ++ [(40,popup)])

    putStrLn "Native float replay passed: popup lifecycle, fullscreen round trip, terminal and panels."
