{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import Data.Maybe (mapMaybe)
import Data.Monoid (Endo(..))
import Data.Text (Text)
import Data.Word (Word32)
import MCMonad
    ( Full(..), Layout(..), MConfig(..), Rectangle(..), WindowRef(..)
    , Query(..), appName, debugOverlays, defaultConfig, doFloatNative, doIgnore, modify )

import Replay

main :: IO ()
main = replayWith config "manage hooks" replay
  where
    config = defaultConfig { layoutHook = Layout Full, manageHook = hook }
    hook = do
        app <- appName
        case app of
            Just "ignored" -> doIgnore
            Just "native" -> doFloatNative
            _ -> do
                -- A failed transform must also roll back the query that supplied it.
                Query $ modify (\s -> s { debugOverlays = True })
                pure (Endo (\_ -> error "The user transform failed."))

popup :: Rectangle
popup = Rectangle 100 100 350 250

window :: Word32 -> Text -> [Pair]
window n app = ["windowId" .= n, "pid" .= (42 :: Int), "appName" .= app, "frame" .= popup]

replay :: Brain -> IO ()
replay brain = do
    opened <- startWith brain (map object [window 1 "broken", window 2 "native", window 3 "ignored"])
    check "startup" [(1, whole), (2, popup)] opened

    event brain "window-created" (window 4 "broken")
    -- A dropped event still reaches this barrier without a layout pass.
    event brain "menu-toggle-debug" []
    created <- through brain (\o -> parseMaybe (.: "cmd") o == Just ("set-debug-overlays" :: Text))
    check "live creation" [(4, whole)] created
  where
    whole = Rectangle 0 0 1200 800

check :: String -> [(Word32, Rectangle)] -> [Object] -> IO ()
check phase expected commands = do
    let frame o = (,) <$> o .: "windowId" <*> o .: "frame"
        frames = mapMaybe (parseMaybe (\o -> o .: "frames" >>= traverse frame)) commands
        snapshot o = (,) <$> o .: "debugOverlays" <*> o .: "ignoredWindows"
        snapshots = mapMaybe (parseMaybe (\o -> o .: "snapshot" >>= snapshot)) commands
    unless (frames == [expected] && snapshots == [(False, [WindowRef 3 42])]) $
        fail (phase ++ " expected one layout " ++ show expected
              ++ ", debug off and only window 3 ignored, got " ++ show (frames, snapshots))
