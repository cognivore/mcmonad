{-# LANGUAGE OverloadedStrings #-}

-- | Run a broken user layout, then a legal partial one, through actual
-- socket dispatch. A failed edit must send nothing and leave focus intact.
module Main where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless)
import Data.Aeson
import qualified Data.Aeson.KeyMap as Keys
import Data.Aeson.Types (Parser, parseMaybe)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Word (Word32)
import MCMonad
    ( Layout(..), LayoutClass(..), MConfig(..), Rectangle(..), WindowRef(..)
    , defaultConfig, io, queryFocusedWindow, windows )
import MCMonad.Core (MState(..), gets)
import MCMonad.IPC (Command(SetDebugOverlays), WindowInfo(..), sendToCore)
import MCMonad.Operations (handleManagedReplacement)
import qualified XMonad.StackSet as W

import Replay

data Custom a = Custom deriving (Show, Read)

instance LayoutClass Custom WindowRef where
    pureLayout _ area stack = case wrWindowId w of
        1 -> [(w, narrow), (w, area)]
        2 -> [(w, narrow), (WindowRef 1 999, area)]
        3 -> repeat (w, narrow)
        4 -> [(w, error "The user layout did not compute its frame.")]
        5 -> [(w, area { rect_w = 0/0 })]
        7 -> []
        _ -> [(w, narrow)]
      where
        w = W.focus stack
        narrow = area { rect_w = 600 }

main :: IO ()
main = replayCases ("layout contract", config, replay) [("sibling repairs", defaultConfig, siblingRepairs)]
  where
    config = defaultConfig
        { layoutHook = Layout Custom
        , mcKeys = const (Map.fromList [((0,0), windows duplicate), ((0,1), busyHook), ((0,2), replace)])
        }
    -- The query lets the parent terminate us in the middle of a hook.
    -- A swallowed stop would outlast the replay's 15-second timeout.
    busyHook = queryFocusedWindow (const (pure ())) >> io (threadDelay 60_000_000)
    -- Use the real replacement handler without a race against the
    -- native event coalescing deadline. Return the result over the socket.
    replace = do
        let old = WindowRef 5 42
            next = WindowInfo 8 42 Nothing Nothing Nothing Nothing False False True True (Rectangle 0 0 600 800)
        watched <- gets (Map.member old . parkRetries)
        handleManagedReplacement old next
        clean <- gets $ \s -> Map.notMember old (parkRetries s)
            && W.member (WindowRef 8 42) (windowset s) && not (W.member old (windowset s))
        sendToCore (SetDebugOverlays (watched && clean))
    duplicate ws = ws { W.hidden = W.workspace (W.current ws) : W.hidden ws }

-- Try two unrelated refusals on the same display. A repair still runs
-- the layout. It must not push another window past its own retry limit.
siblingRepairs :: Brain -> IO ()
siblingRepairs brain = do
    let ids = [1..3 :: Word32]
        pid = 42
        facts = [object ["windowId" .= wid, "pid" .= pid, "hasFullscreenButton" .= True, "frame" .= screenFrame]
                | wid <- ids]
        frames :: [Object] -> Parser [[(WindowRef, Rectangle)]]
        frames replies = do
            let rows = [o | o <- replies, command o == Just "set-frames"]
            let parseFrame o = (,) <$> parseJSON (Object o) <*> o .: "frame"
                parseBatch o = o .: "frames" >>= traverse parseFrame
            traverse parseBatch rows
    started <- startWith brain facts
    targets <- case parseMaybe frames started of
        Just [assignments] | sort (map fst assignments) == [WindowRef wid pid | wid <- ids] ->
            pure assignments
        _ -> fail "Expected three assigned windows at startup."
    let readback wid actual = do
            want <- maybe (fail "Missing the initial frame.") pure (lookup (WindowRef wid pid) targets)
            event brain "window-frame-defied" ["windowId" .= wid, "pid" .= pid, "want" .= want, "frame" .= actual want]
        refuse wid = readback wid (\r -> r { rect_w = rect_w r + 300 })
        check :: [[Word32]] -> IO ()
        check expected = do
            event brain "menu-toggle-debug" []
            replies <- through brain ((== Just "set-debug-overlays") . command)
            let sent = parseMaybe frames replies
                batch wanted = filter (\(w,_) -> wrWindowId w `elem` wanted) targets
            unless (sent == Just (map batch expected)) $
                fail ("Expected repair batches " ++ show expected ++ " but observed " ++ show sent)
    refuse 1
    check [ids]
    refuse 2
    check [[2,3]]
    forM_ [1,2,1,2] $ \wid -> refuse wid >> check [[wid,3]]
    refuse 1 >> refuse 2
    check []
    -- Explicit layout requests may still move all three windows.
    event brain "menu-view-workspace" ["tag" .= ("1" :: Text)]
    check [ids]
    -- Once a readback confirms settlement it can join another full pass.
    readback 1 id
    refuse 3
    check [[1,3]]

command :: Object -> Maybe Text
command = parseMaybe (.: "cmd")

replay :: Brain -> IO ()
replay brain = do
    _ <- startEmpty brain
    forM_ [1..6 :: Word32] $ \wid -> do
        event brain "window-created"
            [ "windowId" .= wid, "pid" .= (42 :: Int)
            , "hasFullscreenButton" .= True, "frame" .= screenFrame ]
        cmds <- through brain ((== Just "set-overlay-state") . command)
        let names = mapMaybe command cmds
            frames = mapMaybe (parseMaybe (.: "frames")) cmds :: [[Object]]
            frame o = (,) <$> o .: "windowId" <*> (o .: "frame" >>= (.: "w"))
            placements = traverse (traverse (parseMaybe frame)) frames
            width = if wid == 6 then 600 else 1200 :: Double
            parked = concat [ ids | o <- cmds, command o == Just "hide-windows"
                                   , Just ids <- [parseMaybe (.: "windows") o] ]
            hiding = ["hide-windows" | wid > 1]
            expected = ["set-frames", "show-windows"] ++ hiding ++
                       ["focus-window", "set-workspace-indicator", "set-overlay-state"]
        unless (names == expected && placements == Just [[(wid, width)]]
                                  && sort parked == [WindowRef n 42 | n <- [1..wid-1]]) $
            fail ("Wrong frame authority or command order for window " ++ show wid
                  ++ ". Got " ++ show (names, placements, parked))
    -- Use a command with a dedicated response as an ordering barrier.
    event brain "hotkey-pressed" ["hotkeyId" .= (0 :: Int)]
    event brain "menu-toggle-debug" []
    direct <- through brain ((== Just "set-debug-overlays") . command)
    unless (mapMaybe command direct == ["set-debug-overlays"]) $
        fail "An invalid workspace edit emitted display commands before rejection."
    event brain "menu-view-workspace" ["tag" .= ("1" :: Text)]
    final <- through brain ((== Just "set-overlay-state") . command)
    let sent = concat (mapMaybe (parseMaybe (.: "frames")) final) :: [Object]
    unless (mapMaybe (parseMaybe (.: "windowId")) sent == [6 :: Int]) $
        fail "The invalid edit disturbed the last usable workspace."
    -- A delayed readback can name a superseded target, a different PID
    -- reusing the number, or a tile now parked by this partial layout.
    let target = Rectangle 0 0 600 800
        wrong = Rectangle 20 0 600 800
        readback :: Word32 -> Int -> Rectangle -> Rectangle -> IO ()
        readback wid pid want got = event brain "window-frame-defied"
            ["windowId" .= wid, "pid" .= pid, "want" .= want, "frame" .= got]
        resends n = do
            event brain "menu-toggle-debug" []
            replies <- through brain ((== Just "set-debug-overlays") . command)
            let count = length (filter ((== Just "set-frames") . command) replies)
            unless (count == n) $
                fail ("Expected " ++ show n ++ " frame retries but observed " ++ show count)
    readback 6 99 target wrong
    readback 6 42 wrong target
    readback 5 42 target wrong
    resends 0
    -- A stable size refusal must not start another budget when a later
    -- layout asks for the same tile. Only a real match or a new target
    -- can retire this episode.
    forM_ [1..16 :: Int] $ \_ -> readback 6 42 target (target {rect_w = 950})
    resends 3
    readback 6 42 target (target {rect_w = 601})
    readback 6 42 target wrong
    resends 1
    -- In contrast to an app-owned popup, a tile still owes its layout
    -- the requested frame until that frame is reported.
    let report frame = event brain "window-frame-changed" ["windowId" .= (6 :: Int), "frame" .= frame]
    report wrong
    resends 1
    report target
    report wrong
    resends 0
    event brain "window-frame-changed" ["windowId" .= (5 :: Int), "frame" .= screenFrame]
    event brain "hotkey-pressed" ["hotkeyId" .= (2 :: Int)]
    replaced <- through brain ((== Just "set-debug-overlays") . command)
    unless ([on | o <- replaced, Just on <- [parseMaybe (.: "on") o]] == [True]) $
        fail "Replacing an omitted window must preserve its slot and retire its parking attempts."
    -- An empty layout is legal even when the arriving tile has focus.
    -- No command can ask the daemon to bring a parked window back.
    event brain "window-created"
        ["windowId" .= (7 :: Int), "pid" .= (42 :: Int), "frame" .= screenFrame]
    empty <- through brain ((== Just "set-overlay-state") . command)
    unless (mapMaybe command empty == ["hide-windows", "set-workspace-indicator", "set-overlay-state"]) $
        fail ("An empty layout should only park its tiles. Got " ++ show (mapMaybe command empty))
    forM_ ["r1", "1" :: Text] $ \tag -> do
        event brain "menu-view-workspace" ["tag" .= tag]
        changed <- through brain ((== Just "reveal") . command)
        unless (all (not . Keys.member "windowId") changed) $
            fail ("Workspace " ++ show tag ++ " tried to reveal a window its layout omitted.")
    event brain "hotkey-pressed" ["hotkeyId" .= (1 :: Int)]
    _ <- through brain ((== Just "query-focused-window") . command)
    putStrLn "Layout contract passed. Stopping the brain during a hotkey action."
