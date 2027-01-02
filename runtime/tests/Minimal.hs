{-# LANGUAGE OverloadedStrings #-}

-- | Start the minimal loop in an isolated home. The exact command stream
-- distinguishes a working, quiet tiler from a desktop with hidden UI.
module Main where

import Commands (checkCommands)
import Control.Concurrent (threadDelay)
import Control.Exception (bracket, onException)
import Control.Monad (forM_, unless, void)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import qualified Data.ByteString.Char8 as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.List (isInfixOf, isPrefixOf, sort)
import Data.Text (Text)
import Data.Word (Word64)
import MCMonad.Core (Timer(..), WindowRef(..))
import MCMonad.IPC (Connection(..), connectToCore, protocolVersion)
import MCMonad.Persistence (SerialState(..), SerStack(..), decodeExtras, seLayouts, slOverrides)
import MCMonad.Runtime (launch, launchMinimal, minimalConfig, noExtensions)
import MCMonad.Runtime.Config (mcWorkspaces, xmonadClassic)
import Network.Socket
import Network.Socket.ByteString (recv)
import System.Directory
import System.Environment (getArgs, getEnvironment, getExecutablePath)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO
import System.Posix.Process (executeFile, getProcessID)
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
    "--configured":tags -> launch noExtensions minimalConfig
        { mcWorkspaces = filter (/= "--protocol-version") tags }
    ["--classic"] -> launch noExtensions (xmonadClassic minimalConfig { mcWorkspaces = ["solo"] })
    [] -> do
        checkCommands
        self <- getExecutablePath
        checkConfigs self
        forM_ [["--configured", "solo"], ["--classic"]] $ \options ->
            mapM_ (checkDisplays (proc self options)) [FirstRun, Confirmed, ReusedNumber, OverflowingFloat]
        putStrLn "Configuration probes and single-workspace startup on three displays passed."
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

withHome :: (FilePath -> (CreateProcess -> CreateProcess) -> IO ()) -> IO ()
withHome test = do
    tmp <- getTemporaryDirectory
    env0 <- getEnvironment
    bracket (mkdtemp (tmp </> "mcr")) removeDirectoryRecursive $ \home -> do
        let dir = home </> ".config" </> "mcmonad"
            environ = ("HOME",home) : filter ((/= "HOME") . fst) env0
            local child = child { env = Just environ, cwd = Just home }
        createDirectoryIfMissing True dir
        test dir local
        exists <- doesFileExist (home </> ".local/state/mcmonad/timers.jsonl")
        expect "no timer journal" False exists

withBrain :: Start -> FilePath -> CreateProcess -> (Handle -> IO ()) -> IO ()
withBrain start dir child run =
    bracket (socket AF_UNIX Stream defaultProtocol) close $ \server -> do
        bind server (SockAddrUnix (dir </> "core.sock"))
        listen server 1
        withCreateProcess child $ \_ _ _ ph -> do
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
                    -- Wait for the final save before removing the home, even
                    -- when the first unexpected command ends the replay.
                    let stop = terminateProcess ph >> waitForProcess ph
                    run h `onException` void stop
                    stop
            expect "replay, publication and clean shutdown" (Just ExitSuccess) result

-- A failed protocol probe must never advertise a configuration that cannot
-- own a StackSet. A normal launch must fail before any connection retry.
checkConfigs :: FilePath -> IO ()
checkConfigs self = withHome $ \dir local -> do
    let run args = timeout 3_000_000 $
            readCreateProcessWithExitCode (local (proc self ("--configured" : args))) ""
        probe = ["--protocol-version"]
        cases = [([], "At least one"), (["1",""], "nonempty"), (["a","b","a"], "unique")]
        saved = dir </> "mcmonad.state"
    writeFile saved legacy
    run ("solo" : probe) >>= expect "valid config probe" (Just (ExitSuccess, show protocolVersion ++ "\n", ""))
    forM_ cases $ \(tags, reason) -> forM_ [probe, []] $ \flags -> do
        result <- run (tags ++ flags)
        case result of
            Just (ExitFailure _, "", message) | reason `isInfixOf` message -> pure ()
            _ -> fail ("Unexpected workspace configuration result for " ++ reason ++ ". " ++ show result)
    listDirectory dir >>= expect "probe and invalid launches made no backups" ["mcmonad.state"]
    readFile' saved >>= expect "probe and invalid launches left original state intact" legacy

data Placement = FirstRun | Confirmed | ReusedNumber | OverflowingFloat

-- There are more displays than workspaces. On restore the only assignment
-- belongs to the final display, so stopping at the first empty slot loses it.
checkDisplays :: CreateProcess -> Placement -> IO ()
checkDisplays child previous = withHome $ \dir local -> do
    -- Only this test process can be probed for a missing saved window.
    owner <- fromIntegral <$> getProcessID
    let path = dir </> "mcmonad.state"
        pending = WindowRef 11 owner
        live = WindowRef 11 (if owner == 42 then 43 else 42)
        state sid focused rest = SerialState 4 [("solo", Just (SerStack focused [] rest))]
                                 "solo" [] [("solo", sid)] [] 1
        (before, target, after) = case previous of
            FirstRun -> (Nothing, 0, state 0 live [])
            Confirmed -> (Just (state 2 live []), 2, state 2 live [])
            -- The fraction fits a Double, but its projection onto this
            -- display does not. Keep the workspace, restore as a tile.
            OverflowingFloat ->
                let placed = state 2 live []
                    huge = (0,0,10^(306 :: Int),1)
                in (Just placed { ssFloating = [(live,huge)] }, 2, placed)
            ReusedNumber -> (Just (state 2 pending []), 2, state 2 pending [live])
        awaitSave = do
            saved <- doesFileExist (path ++ ".extras")
            unless saved (threadDelay 10000 >> awaitSave)
    forM_ before (writeFile path . show)
    withBrain Fresh dir (local child) $ \h -> do
        let send = BL.hPutStrLn h . encode . object
            event :: Text -> [Pair] -> IO ()
            event name fields = send (("event" .= name) : fields)
            command :: Text -> IO Object
            command name = do
                msg <- BS.hGetLine h >>= either fail pure . eitherDecodeStrict'
                expect "display startup" (Just name) (parseMaybe (.: "cmd") msg)
                pure msg
            frame i = object ["x" .= (1200 * i :: Int), "y" .= (0::Int)
                             , "w" .= (1200::Int), "h" .= (800::Int)]
            display offset i role = object ["screenId" .= (17 + i), "role" .= role, "frame" .= frame (i + offset)]
            screens offset = zipWith (display offset) [0..] ["primary", "secondary", "tertiary" :: Text]
            win = object ["windowId" .= wrWindowId live, "pid" .= wrPid live, "frame" .= frame 0]
        event "ready" ["protocolVersion" .= protocolVersion]
        void (command "query-screens")
        send ["response" .= ("screens"::Text), "screens" .= screens 0]
        mapM_ command ["register-hotkeys", "query-windows"]
        send ["response" .= ("windows"::Text), "windows" .= [win]]
        reply <- command "set-frames"
        let assignment f = (,) <$> (WindowRef <$> f .: "windowId" <*> f .: "pid")
                               <*> (f .: "frame" >>= (.: "x"))
            assignments o = o .: "frames" >>= traverse assignment
        expect "only the live owner on the assigned screen"
            (Just [(live, 1200 * target :: Int)]) (parseMaybe assignments reply)
        -- A display change reuses those same positional slots. The IDs
        -- on the wire need not be the zero-based saved workspace indices.
        forM_ [-2, 0] $ \offset -> do
            event "screens-changed" ["screens" .= screens offset]
            changed <- command "set-frames"
            expect "the assigned screen moved but the workspace stayed on it"
                (Just [(live, 1200 * (target + offset))]) (parseMaybe assignments changed)
        awaitSave
    contents <- readFile' path
    expect "saved ownership and pending placement" (Just after) (readMaybe contents)

data Extras = Complete | Missing | Corrupt

check :: Start -> FilePath -> FilePath -> CreateProcess -> IO ()
check start active untouched child = forM_ [Complete, Missing, Corrupt] $ \source -> withHome $ \dir local -> do
    let path = dir </> active
        extras = path ++ ".extras"
        previous = "{\"version\":1,\"learnedAffinity\":[],\"nativeFloats\":[]}"
        sentinel = dir </> untouched
        bad = "broken extras"
        savedFull = do
            saved <- BL.readFile extras >>= either fail pure . decodeExtras
            pure (maybe False (not . null . slOverrides) (seLayouts saved))
        awaitSave = do
            present <- doesFileExist extras
            ready <- if present then savedFull else pure False
            unless ready (threadDelay 10000 >> awaitSave)
    writeFile path legacy
    case source of
        Complete -> writeFile extras previous
        Missing -> pure ()
        Corrupt -> writeFile extras bad
    writeFile sentinel "other profile state"
    writeFile (sentinel ++ ".extras") "other profile extras"
    withBrain start dir (local child) $ \h -> do
        replay h
        -- Require a save by the running loop before testing shutdown.
        awaitSave
    readFile' sentinel >>= expect "other profile state" "other profile state"
    readFile' (sentinel ++ ".extras") >>= expect "other profile extras" "other profile extras"
    names <- listDirectory dir
    expect "no other profile backups" [untouched, untouched ++ ".extras"]
        (sort (filter (isPrefixOf untouched) names))
    forM_ [".prev", ".unknown-workspaces"] $ \suffix -> do
        readFile' (path ++ suffix) >>= expect "original checkpoint" legacy
        case source of
            Complete -> readFile' (extras ++ suffix) >>= expect "original extras" previous
            _ -> doesPathExist (extras ++ suffix) >>= expect "no unusable extras copied" False
    case source of
        Corrupt -> readFile' (extras ++ ".bak") >>= expect "quarantined extras" bad
        _ -> doesPathExist (extras ++ ".bak") >>= expect "no extras quarantined" False
    savedFull >>= expect "saved Full layout" True
    contents <- readFile' path
    case readMaybe contents :: Maybe (SerialState WindowRef) of
        Nothing -> fail "A version-4 reader could not load the saved desktop."
        Just s -> do
            expect "saved revision" 4 (ssVersion s)
            expect "number workspaces" (map show [1..9 :: Int]) (sort (map fst (ssStacks s)))
            expect "unmodified timer" [Timer 5 "reserved" 2000000000 "1" Nothing] (ssTimers s)
            expect "timer sequence" 6 (ssNextTimerId s)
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
    event "ready" ["protocolVersion" .= protocolVersion]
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
    -- A notification from an old owner can precede the enumeration reply.
    -- It must not disarm the filter for the subsequent layout echo.
    let observed pid = event "focused-window-changed" ["windowId" .= (11::Int), "pid" .= (pid::Int)]
    observed 101
    observed 42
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
    void (command "hide-windows")
    request <- command "query-focused-window"
    ticket <- maybe (fail "No focus request ID") pure (parseMaybe (.: "id") request :: Maybe Word64)
    BS.hPutStrLn h ("empty\",\"id\":" <> BS.pack (show ticket) <> "}")
    press 0x12  -- 1, Full remembered
    tiles [(22,1200)]
    mapM_ command ["show-windows","hide-windows","focus-window","warp-mouse","reveal"]
