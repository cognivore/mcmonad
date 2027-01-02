{-# LANGUAGE OverloadedStrings #-}

-- | Replay the wire protocol against the real event loop: a brain running
-- the default config in an isolated home, with this process in the
-- daemon's place on the other end of the socket.
module Replay
    ( replayMain, replayWith, replayCases
    , Brain, brainHome
    , event, burst
    , sendMessage
    , through
    , screenFrame
    , screenInfo
    , startEmpty, startWith
    ) where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import qualified Data.ByteString.Char8 as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Text (Text)
import MCMonad (Layout, MConfig, mcmonad, defaultConfig)
import Network.Socket
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory, makeAbsolute, removeDirectoryRecursive)
import System.Environment (getArgs, getEnvironment, getExecutablePath)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO
import System.IO.Error (tryIOError)
import System.Posix.Temp (mkdtemp)
import System.Process
import System.Timeout (timeout)

-- | The daemon's end of a connection to a running brain.
data Brain = Brain Handle FilePath

-- | Tests inspect only files in this throwaway home, never the caller's.
brainHome :: Brain -> FilePath
brainHome (Brain _ home) = home

-- | Run a replay. The optional binary argument runs the same assertions
-- against the user's compiled config.
replayMain :: String -> (Brain -> IO ()) -> IO ()
replayMain = replayWith defaultConfig

-- | Run a config-specific test against the real event loop.
replayWith :: MConfig Layout -> String -> (Brain -> IO ()) -> IO ()
replayWith config name replay = replayCases (name, config, replay) []

type Scenario = (String, MConfig Layout, Brain -> IO ())

-- Each variant gets its own brain and empty home. An external binary
-- still runs only the default case, since it supplies its own config.
replayCases :: Scenario -> [Scenario] -> IO ()
replayCases (name, config, replay) variants = getArgs >>= \args -> case args of
    ["--test-child"] -> mcmonad config
    ["--test-child", label] -> case [cfg | (k, cfg, _) <- variants, k == label] of
        [cfg] -> mcmonad cfg
        _ -> fail ("Expected a unique replay config labelled " ++ show label)
    [] -> do
        self <- getExecutablePath
        isolated name replay (proc self ["--test-child"])
        forM_ variants $ \(label, _, check) ->
            isolated label check (proc self ["--test-child", label])
    [path] -> makeAbsolute path >>= \binary -> isolated name replay (proc binary [])
    _ -> fail "Expected an optional compiled mcmonad binary to replay against."

isolated :: String -> (Brain -> IO ()) -> CreateProcess -> IO ()
isolated name replay child = do
    tmp <- getTemporaryDirectory
    env0 <- getEnvironment
    bracket (mkdtemp (tmp </> "mcf")) removeDirectoryRecursive $ \home -> do
        let dir = home </> ".config" </> "mcmonad"
        createDirectoryIfMissing True dir
        bracket (socket AF_UNIX Stream defaultProtocol) close $ \server -> do
            bind server (SockAddrUnix (dir </> "core.sock"))
            listen server 1
            let testEnv = ("HOME",home) : filter ((/= "HOME") . fst) env0
            withCreateProcess child { env = Just testEnv, cwd = Just home } $ \_ _ _ ph -> do
                result <- timeout 15000000 $ do
                    (client,_) <- accept server
                    bracket (socketToHandle client ReadWriteMode) hClose $ \h -> do
                        hSetBuffering h LineBuffering
                        -- Let the child finish saving before an assertion
                        -- failure tears down its temporary home.
                        outcome <- tryIOError (replay (Brain h home))
                        -- Stop with the socket open, as during a brain-only
                        -- restart. A crash on shutdown fails the replay.
                        terminateProcess ph
                        status <- waitForProcess ph
                        either ioError (const (pure status)) outcome
                unless (result == Just ExitSuccess) $ fail $
                    "The " ++ name ++ " replay expected clean shutdown within 15s, got " ++ show result

-- | Send one raw message to the brain.
sendMessage :: Brain -> [Pair] -> IO ()
sendMessage (Brain h _) = BL.hPutStrLn h . encode . object

-- | Send one event to the brain.
event :: Brain -> Text -> [Pair] -> IO ()
event brain name fields = burst brain [(name, fields)]

-- Put a burst in one write so a delay between sends cannot split the pair.
burst :: Brain -> [(Text, [Pair])] -> IO ()
burst (Brain h _) messages = BS.hPut h . BL.toStrict . BL.unlines $
    [encode (object (("event" .= name) : fields)) | (name,fields) <- messages]

-- | Read the brain's commands up to and including the first that satisfies
-- the predicate, oldest first.
through :: FromJSON a => Brain -> (a -> Bool) -> IO [a]
through brain@(Brain h _) wanted = do
    actual <- BS.hGetLine h >>= either fail pure . eitherDecodeStrict'
    if wanted actual then pure [actual] else (actual :) <$> through brain wanted

-- | The replay's one display.
screenFrame :: Value
screenFrame = object ["x" .= (0::Int), "y" .= (0::Int), "w" .= (1200::Int), "h" .= (800::Int)]

-- | How the daemon reports it.
screenInfo :: Value
screenInfo = object
    ["screenId" .= (0::Int), "role" .= ("primary"::Text), "frame" .= screenFrame]

-- | Answer the brain's startup handshake with one display and no windows.
-- Returns the commands it sent on the way, oldest first.
startEmpty :: Brain -> IO [Object]
startEmpty brain = startWith brain []

-- | Answer the handshake with an existing set of windows on one display.
startWith :: Brain -> [Value] -> IO [Object]
startWith brain existing = do
    event brain "ready" ["protocolVersion" .= (22 :: Int)]
    screens <- command "query-screens"
    event brain "screens-changed" ["screens" .= [screenInfo]]
    asked <- command "query-windows"
    sendMessage brain ["response" .= ("windows"::Text), "windows" .= existing]
    started <- command "set-debug-overlays"
    pure (screens ++ asked ++ started)
  where
    command :: Text -> IO [Object]
    command name = through brain (\o -> parseMaybe (.: "cmd") o == Just name)
