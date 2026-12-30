{-# LANGUAGE OverloadedStrings #-}

-- | Start the minimal loop in an isolated home. The exact command stream
-- distinguishes a working, quiet tiler from a desktop with hidden UI.
module Main where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (unless, void)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import qualified Data.ByteString.Char8 as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.List (isPrefixOf, sort)
import Data.Text (Text)
import MCMonad.Core (Timer(..), WindowRef(..))
import MCMonad.IPC (Connection(..), connectToCore)
import MCMonad.Persistence (SerialState(..), decodeExtras, seLayouts, slOverrides)
import MCMonad.Runtime (launch, launchMinimal, minimalConfig, noExtensions)
import Network.Socket
import Network.Socket.ByteString (recv)
import System.Directory
import System.Environment (getArgs, getEnvironment, getExecutablePath)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO
import System.Posix.Process (executeFile)
import System.Posix.Temp (mkdtemp)
import System.Process
import System.Timeout (timeout)
import Text.Read (readMaybe)

main :: IO ()
main = getArgs >>= \args -> case args of
    ["--child"] -> launchMinimal
    ["--exec-child"] -> bracket connectToCore (hClose . connHandle) $ \_ -> do
        self <- getExecutablePath
        executeFile self False ["--desktop-child"] Nothing
    ["--desktop-child"] -> launch noExtensions minimalConfig
    [] -> do
        self <- getExecutablePath
        check Fresh "minimal.state" "mcmonad.state" (proc self ["--child"])
        -- The same configuration through the public desktop entry point
        -- still uses the original desktop files, even with no extensions.
        check Reload "mcmonad.state" "minimal.state" (proc self ["--exec-child"])
    [path] -> makeAbsolute path >>= \binary -> check Fresh "minimal.state" "mcmonad.state" (proc binary [])
    _ -> fail "Expected an optional minimal mcmonad binary."

-- A version-4 state file from before timer durations were stored. The
-- disabled extension must preserve both the timer and its next identifier.
legacy :: String
legacy = "SerialState {ssVersion = 4, ssStacks = [(\"1\",Nothing),"
      ++ "(\"retired\",Just (SerStack {ssFocus = WindowRef {wrWindowId = 11, wrPid = 42}, "
      ++ "ssUp = [], ssDown = []}))], ssCurrentTag = \"1\", "
      ++ "ssFloating = [], ssAffinity = [(\"1\",0)], ssTimers = [Timer {tmId = 5, "
      ++ "tmLabel = \"reserved\", tmFireAt = 2000000000.0, tmWorkspace = \"1\"}], ssNextTimerId = 6}"

data Start = Fresh | Reload

check :: Start -> FilePath -> FilePath -> CreateProcess -> IO ()
check start active untouched child = do
    tmp <- getTemporaryDirectory
    env0 <- getEnvironment
    bracket (mkdtemp (tmp </> "mcr")) removeDirectoryRecursive $ \home -> do
        let dir = home </> ".config" </> "mcmonad"
            path = dir </> active
            extras = path ++ ".extras"
            previous = "{\"version\":1,\"learnedAffinity\":[],\"nativeFloats\":[]}"
            sentinel = dir </> untouched
            environ = ("HOME",home) : filter ((/= "HOME") . fst) env0
            savedFull = do
                saved <- BL.readFile extras >>= either fail pure . decodeExtras
                pure (maybe False (not . null . slOverrides) (seLayouts saved))
            awaitSave = do
                ready <- savedFull
                unless ready (threadDelay 10000 >> awaitSave)
        createDirectoryIfMissing True dir
        writeFile path legacy
        writeFile extras previous
        writeFile sentinel "other profile state"
        writeFile (sentinel ++ ".extras") "other profile extras"
        bracket (socket AF_UNIX Stream defaultProtocol) close $ \server -> do
            bind server (SockAddrUnix (dir </> "core.sock"))
            listen server 1
            withCreateProcess child { env = Just environ, cwd = Just home } $ \_ _ _ ph -> do
                result <- timeout 15000000 $ do
                    -- The daemon serves one client at a time. After an exec
                    -- it must see EOF before it can accept the new image.
                    case start of
                        Fresh -> pure ()
                        Reload -> bracket (fst <$> accept server) close $ \old -> do
                            ended <- timeout 3000000 (recv old 1)
                            expect "old socket closed on exec" (Just BS.empty) ended
                    (client,_) <- accept server
                    bracket (socketToHandle client ReadWriteMode) hClose $ \h -> do
                        hSetBuffering h LineBuffering
                        replay h
                        -- Require a save by the running loop, then separately
                        -- check that shutdown wrote to the same profile.
                        awaitSave
                        terminateProcess ph
                        waitForProcess ph
                expect "replay, publication and clean shutdown" (Just ExitSuccess) result
        readFile' sentinel >>= expect "other profile state" "other profile state"
        readFile' (sentinel ++ ".extras") >>= expect "other profile extras" "other profile extras"
        names <- listDirectory dir
        expect "no other profile backups" [untouched, untouched ++ ".extras"]
            (sort (filter (isPrefixOf untouched) names))
        mapM_ (\suffix -> do
            readFile' (path ++ suffix) >>= expect "original checkpoint" legacy
            readFile' (extras ++ suffix) >>= expect "original extras" previous)
            [".prev", ".unknown-workspaces"]
        savedFull >>= expect "saved Full layout" True
        contents <- readFile' path
        case readMaybe contents :: Maybe (SerialState WindowRef) of
            Nothing -> fail "A version-4 reader could not load the saved desktop."
            Just s -> do
                expect "saved revision" 4 (ssVersion s)
                expect "number workspaces" (map show [1..9 :: Int]) (sort (map fst (ssStacks s)))
                expect "unmodified timer" [Timer 5 "reserved" 2000000000 "1" Nothing] (ssTimers s)
                expect "timer sequence" 6 (ssNextTimerId s)
        exists <- doesFileExist (home </> ".local/state/mcmonad/timers.jsonl")
        expect "no timer journal" False exists
    putStrLn ("Tall / Full, workspace keys and isolated restart state passed for " ++ active)

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect label wanted actual = unless (actual == wanted) $
    fail (label ++ " expected " ++ show wanted ++ ", observed " ++ show actual)

replay :: Handle -> IO ()
replay h = do
    let send = BL.hPutStrLn h . encode . object
        event :: Text -> [Pair] -> IO ()
        event name fields = send (("event" .= name) : fields)
        command :: Text -> IO Object
        command name = do
            msg <- BS.hGetLine h >>= either fail pure . eitherDecodeStrict'
            expect "minimal command stream" (Just name) (parseMaybe (.: "cmd") msg)
            pure msg
        screen = object ["x" .= (0::Int),"y" .= (0::Int),"w" .= (1200::Int),"h" .= (800::Int)]
        display = object ["screenId" .= (0::Int), "role" .= ("primary"::Text), "frame" .= screen]
        win w = object ["windowId" .= w, "pid" .= (42::Int), "frame" .= screen]
        frame o = (,) <$> o .: "windowId" <*> (o .: "frame" >>= (.: "w"))
        tiles :: [(Int,Int)] -> IO ()
        tiles desired = do
            msg <- command "set-frames"
            expect "window tiling" (Just desired) (parseMaybe (\o -> o .: "frames" >>= traverse frame) msg)
    event "ready" ["protocolVersion" .= (21::Int)]
    void (command "query-screens")
    event "screens-changed" ["screens" .= [display]]
    keys <- command "register-hotkeys"
    let triple o = (,,) <$> o .: "modifiers" <*> o .: "keyCode" <*> o .: "id"
        bindings = parseMaybe (\o -> o .: "hotkeys" >>= traverse triple) keys :: Maybe [(Int,Int,Int)]
        press k = case [i | Just xs <- [bindings], (2048,kc,i) <- xs, kc == k] of
            [i] -> event "hotkey-pressed" ["hotkeyId" .= i]
            _ -> fail ("Missing or duplicate minimal Option binding for key " ++ show k)
    expect "only tiling, focus and workspace bindings" (Just 36) (length <$> bindings)
    void (command "query-windows")
    send ["response" .= ("windows"::Text), "windows" .= map win [11,22 :: Int]]
    tiles [(22,600),(11,600)]

    -- Queue valid extension events before the next real key. Any extra
    -- response changes the expected stream and fails at its first command.
    event "menu-toggle-debug" []
    event "timer-start" ["seconds" .= (60::Int), "label" .= ("inactive"::Text)]
    event "link-opened" ["id" .= (2::Int), "senderPids" .= ([]::[Int]), "retarget" .= True]
    press 0x31  -- Space, switch to Full
    tiles [(22,1200)]
    hidden <- command "hide-windows"
    expect "park omitted tile" (Just [WindowRef 11 42]) (parseMaybe (.: "windows") hidden)
    press 0x13  -- 2, empty workspace
    mapM_ command ["hide-windows","reveal"]
    -- A partial event must neither postpone focus confirmation nor lose
    -- its prefix when the 250 ms deadline fires.
    event "user-mouse-down" []
    event "focused-window-changed" ["windowId" .= (22::Int), "pid" .= (42::Int)]
    BS.hPut h "{\"event\":\"focused-window-query-"
    hFlush h
    mapM_ command ["hide-windows","query-focused-window"]
    BS.hPutStrLn h "empty\"}"
    press 0x12  -- 1, Full remembered
    tiles [(22,1200)]
    mapM_ command ["show-windows","hide-windows","focus-window","warp-mouse","reveal"]
