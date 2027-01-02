{-# LANGUAGE OverloadedStrings #-}

-- | Full startup and timer lifecycle through the real socket and state file.
-- These imports are available to clients depending only on mcmonad.
module Main where

import Control.Concurrent.MVar (newMVar)
import Control.Monad (forM_, unless)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString.Char8 as BS
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (newIORef)
import Data.Maybe (mapMaybe)
import Data.Ratio ((%))
import Data.Text (Text)
import qualified Data.Text as Text
import MCMonad
    ( Choose(..), CL(..), Full(..), Layout(..), LayoutClass(..), MConfig(..)
    , (|||), defaultConfig, integrate, tile )
import MCMonad.Core (Connection(..), MConf(..), WindowRef(..), Timer(..), modify, nextTimerId)
import MCMonad.Persistence (SerStack(..), SerialState(..), persistenceVersion)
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
    let lastId = defaultConfig { startupHook = modify $ \s -> s { nextTimerId = maxBound - 1 } }
        ratioCfg = defaultConfig { layoutHook = ratioDefault }
    replayCases ("full desktop", defaultConfig, testDesktop)
        [ ("last timer ID", lastId, lastTimer)
        , ("lazy invalid ratio layout", ratioCfg, badRatioLayouts)
        ]

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect what wanted got = unless (wanted == got) $
    fail (what ++ " expected " ++ show wanted ++ ", got " ++ show got)

command :: Object -> Maybe Text
command = parseMaybe (.: "cmd")

-- One assignable ID is left. Neither a second start nor a snooze may
-- wrap the counter, reissue an ID, append a journal entry or publish a list.
lastTimer :: Brain -> IO ()
lastTimer brain = do
    _ <- startEmpty brain
    let fields = ["label" .= ("fixture" :: Text), "seconds" .= (0.5 :: Double)]
    event brain "timer-start" fields
    event brain "timer-start" fields
    event brain "timer-snooze" ("workspace" .= ("1" :: Text) : fields)
    event brain "menu-toggle-debug" []
    replies <- through brain ((== Just "set-debug-overlays") . command)
    expect "one timer publication" ["set-timers", "set-debug-overlays"] (mapMaybe command replies)
    file <- readFile' (brainHome brain </> ".config/mcmonad/mcmonad.state")
    stored <- maybe (fail "Expected the last safe timer to be saved.") pure
        (readMaybe file :: Maybe (SerialState WindowRef))
    expect "last timer" [(maxBound - 1, Just 0.5)] [(tmId t, tmDurationSec t) | t <- ssTimers stored]
    expect "counter never wraps" maxBound (ssNextTimerId stored)
    journal <- BS.readFile (brainHome brain </> ".local/state/mcmonad/timers.jsonl")
    expect "no entries for refused timers" 1 (length (BS.lines journal))

-- Mirrors XMonad.Layout.ThreeColumns.ThreeCol's Rational parameters without
-- adding xmonad-contrib to the desktop replay test's dependencies.
data RatioCols a = RatioCols !Int !Rational !Rational
    deriving (Show, Read)

instance LayoutClass RatioCols WindowRef where
    pureLayout (RatioCols n _ frac) rect stack =
        let ws = integrate stack
        in zip ws (tile (fromRational frac) rect n (length ws))

ratioDefault :: Layout WindowRef
ratioDefault = Layout (RatioCols 1 (3 % 100) (1 % 3) ||| Full)

badRatioLayouts :: Brain -> IO ()
badRatioLayouts brain = do
    let dir = brainHome brain </> ".config/mcmonad"
        w wid = WindowRef wid 42
        saved = SerialState
            { ssVersion = persistenceVersion
            , ssStacks =
                [ ("1", Just (SerStack (w 10) [] [w 20]))
                , ("3", Just (SerStack (w 30) [] [w 31]))
                ]
            , ssCurrentTag = "1"
            , ssFloating = []
            , ssAffinity = [("1", 0)]
            , ssTimers = []
            , ssNextTimerId = 1
            }
        showLayout :: Choose RatioCols Full WindowRef -> Text
        showLayout = Text.pack . show . Layout
        good3 = showLayout (Choose CR (RatioCols 1 (3 % 100) (1 % 3)) Full)
        good4 = showLayout (Choose CL (RatioCols 1 (3 % 100) (1 % 2)) Full)
        bad1 = "Choose CL (RatioCols 1 (1%0) (1%3)) Full" :: Text
        bad2 = "Choose CR (RatioCols 1 (1%0) (1%3)) Full" :: Text
        extras = object
            [ "version" .= (1 :: Int)
            , "learnedAffinity" .= ([] :: [Value])
            , "nativeFloats" .= ([] :: [Value])
            , "layouts" .= object
                [ "default" .= Text.pack (show ratioDefault)
                , "workspaces" .= object
                    [ "1" .= bad1
                    , "2" .= bad2
                    , "3" .= good3
                    , "4" .= good4
                    ]
                ]
            ]
        win wid = object
            [ "windowId" .= (wid :: Int), "pid" .= (42 :: Int)
            , "hasFullscreenButton" .= True, "frame" .= screenFrame ]
        frame o = (,) <$> o .: "windowId" <*> ((round :: Double -> Int) <$> (o .: "frame" >>= (.: "w")))
        tiles cmds = traverse (traverse (parseMaybe frame)) (mapMaybe (parseMaybe (.: "frames")) cmds :: [[Object]])
    writeFile (dir </> "mcmonad.state") (show saved)
    LBS.writeFile (dir </> "mcmonad.state.extras") (encode extras)
    startup <- startWith brain (map win [10, 20, 30, 31])
    expect "workspace 1 fell back to configured default" (Just [[(10 :: Int, 400), (20, 800)]]) (tiles startup)
    raw <- BS.readFile (dir </> "mcmonad.state.extras")
    stored <- either fail pure (eitherDecodeStrict' raw :: Either String Object)
    expect "good layout overrides preserved and bad lazy overrides dropped"
        (Just (object ["3" .= good3, "4" .= good4]))
        (parseMaybe (\o -> o .: "layouts" >>= (.: "workspaces")) stored)
    event brain "menu-view-workspace" ["tag" .= ("3" :: Text)]
    switched <- through brain ((== Just "reveal") . command)
    expect "workspace 3 kept its saved Full override" (Just [[(30 :: Int, 1200)]]) (tiles switched)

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
    -- The interval fits Int64, but its deadline at the current epoch does not.
    -- Neither path may publish an unreadable state or reserve the next ID.
    let far = "seconds" .= (9223372036854774784 :: Double)
    event brain "timer-start" [far, "label" .= label]
    event brain "timer-snooze" (far : reminder)
    barrier
    afterOverflow <- state
    expect "retained the only valid timer" [1] (map tmId (ssTimers afterOverflow))
    expect "did not spend a timer id" 2 (ssNextTimerId afterOverflow)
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
    -- A reminder may outlive its workspace. Keep the click in the journal
    -- without sending a layout, workspace indicator or Space switch.
    event brain "timer-jump" ["label" .= label, "workspace" .= ("removed" :: Text)]
    barrier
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
        ["started","snoozed","cancelled","fired","dismissed","jumped","jumped","started","cancelled"::Text]
        (mapMaybe (parseMaybe (.: "event")) rows)
    expect "timer jump destinations" ["removed", "2" :: Text]
        [tag | row <- rows, parseMaybe (.: "event") row == Just ("jumped" :: Text)
             , Just tag <- [parseMaybe (.: "workspace") row]]

    -- Drive the real key map. A count alone would not detect exchanged
    -- palette columns or commands connected to the wrong launcher mode.
    let triple o = (,,) <$> o .: "modifiers" <*> o .: "keyCode" <*> o .: "id"
        keys = mapMaybe (parseMaybe triple) registered :: [(Int,Int,Int)]
        press mods code =
            case [i | (m, k, i) <- keys, m == mods, k == code] of
                [i] -> event brain "hotkey-pressed" ["hotkeyId" .= i]
                _ -> fail ("Missing or duplicate desktop binding " ++ show (mods, code))
    forM_ [(0x800, "command"), (0xa00, "window"), (0x1800, "new-window")] $
        \(mask, mode) -> do
            press mask 0x23
            replies <- waitFor "show-spotlight"
            expect "launcher mode" [mode :: Text] (mapMaybe (parseMaybe (.: "mode")) replies)
    let visit mask code workspace = do
            press mask code
            replies <- waitFor "reveal"
            expect "workspace indicator" [workspace :: Text] (mapMaybe (parseMaybe (.: "tag")) replies)
    visit 0x800 0x00 "a"
    forM_ [(0x1b00, "rrgmrgmrgm"), (0xb00, "bbfabfabfa"),
           (0x1300, "yycwycwycw"), (0x1a00, "ppotpotpot")] $
        \(mask, colours) ->
            forM_ (zip3 colours ['0'..'9'] [0x52,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5b,0x5c]) $
                \(c, digit, code) -> visit mask code (Text.pack [c, digit])
    putStrLn "Desktop startup, timer journal, launcher and 40 palette bindings passed."
