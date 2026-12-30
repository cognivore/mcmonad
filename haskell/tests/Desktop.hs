{-# LANGUAGE OverloadedStrings #-}

-- | Full startup and timer lifecycle through the real socket and state file.
-- These imports are available to clients depending only on mcmonad.
module Main where

import Control.Concurrent.MVar (newMVar)
import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString.Char8 as BS
import Data.IORef (newIORef)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import MCMonad.Core (Connection(..), MConf(..), WindowRef, Timer(..))
import MCMonad.Persistence (SerialState(..))
import System.FilePath ((</>))
import System.IO (readFile', stdin)
import Text.Read (readMaybe)
import Replay

main :: IO ()
main = do
    -- Positional construction, record access and record update all predate
    -- the runtime's internal snapshot hook.
    lock <- newMVar ()
    mirror <- newIORef Nothing
    armed <- newIORef False
    let env = MConf (Connection stdin lock) "Tall" mirror armed
    expect "MConf update" "Full" (layoutDefault (env { layoutDefault = "Full" }))
    replayMain "full desktop" testDesktop

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect what wanted got = unless (wanted == got) $
    fail (what ++ " expected " ++ show wanted ++ ", got " ++ show got)

command :: Object -> Maybe Text
command = parseMaybe (.: "cmd")

testDesktop :: Brain -> IO ()
testDesktop brain = do
    startup <- startEmpty brain
    expect "startup commands" 9 (length startup)
    expect "startup order"
        [ "query-screens", "register-hotkeys", "set-ocr-index", "set-link-browsers"
        , "query-windows", "set-workspace-indicator", "set-overlay-state"
        , "set-timers", "set-debug-overlays" ] (mapMaybe command startup)
    let registered = concat (mapMaybe (parseMaybe (.: "hotkeys")) startup) :: [Object]
    expect "default hotkey count" 147 (length registered)
    expect "contiguous ids" [0..146::Int] (mapMaybe (parseMaybe (.: "id")) registered)
    expect "OCR and debug defaults" [True,False] (mapMaybe (parseMaybe (.: "on")) startup)
    expect "link defaults" [[]::[Text]] (mapMaybe (parseMaybe (.: "bundleIds")) startup)

    let home = brainHome brain
        waitFor name = through brain ((== Just name) . command)
        sync expected = do
            batch <- waitFor "set-timers"
            expect "one timer response" ["set-timers"] (mapMaybe command batch)
            let entries = concat (mapMaybe (parseMaybe (.: "timers")) batch)
                fields o = (,,) <$> o .: "id" <*> o .: "workspace" <*> o .: "durationSec"
            expect "timer list" expected (mapMaybe (parseMaybe fields) entries :: [(Int,Text,Int)])
        label = "example" :: Text
        start = event brain "timer-start" ["seconds" .= (60::Int),"label" .= label]
        reminder = ["label" .= label,"workspace" .= ("2"::Text)]
        barrier = do
            event brain "menu-toggle-debug" []
            replies <- waitFor "set-debug-overlays"
            expect "no duplicate event handlers" ["set-debug-overlays"] (mapMaybe command replies)
        state = do
            file <- readFile' (home </> ".config/mcmonad/mcmonad.state")
            maybe (fail "Cannot read the persisted timer list.") pure
                (readMaybe file :: Maybe (SerialState WindowRef))
    start
    sync [(1,"1",60)]
    event brain "timer-snooze" (("seconds" .= (90::Int)) : reminder)
    sync [(1,"1",60),(2,"2",90)]
    event brain "timer-cancel" ["id" .= (1::Int)]
    sync [(2,"2",90)]
    barrier
    beforeFire <- state
    expect "snooze persisted" [2] (map tmId (ssTimers beforeFire))
    event brain "timer-fired" ["id" .= (2::Int)]
    sync []
    event brain "timer-dismiss" reminder
    event brain "timer-jump" reminder
    jumped <- waitFor "reveal"
    expect "timer jump order" ["set-workspace-indicator","set-overlay-state","reveal"]
        (mapMaybe command jumped)
    start
    sync [(3,"2",60)]
    event brain "timer-cancel-all" []
    sync []
    barrier
    final <- state
    expect "cancelled timer list" [] (ssTimers final)
    expect "timer id after cancellations" 4 (ssNextTimerId final)
    expect "timer jump workspace" "2" (ssCurrentTag final)
    bytes <- BS.readFile (home </> ".local/state/mcmonad/timers.jsonl")
    rows <- traverse (either fail pure . eitherDecodeStrict') (BS.lines bytes)
    expect "journal event order"
        ["started","snoozed","cancelled","fired","dismissed","jumped","started","cancelled"::Text]
        (mapMaybe (parseMaybe (.: "event")) rows)
    putStrLn "Full desktop startup, timer commands, state and journal passed."
