{-# LANGUAGE OverloadedStrings #-}

-- The same entry point as the packaged mcmonadctl, with a disposable HOME.
module Main (main) where

import Control.Concurrent (forkFinally, killThread, threadDelay, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket, throwIO)
import Control.Monad (unless)
import qualified Data.ByteString.Char8 as BS
import Data.List (isInfixOf)
import qualified MCMonad.Control.CLI as Client
import Network.Socket
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory, removeDirectoryRecursive)
import System.Environment (getArgs, getEnvironment, getExecutablePath, withArgs)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (IOMode(ReadWriteMode), hClose, hFlush, hSetBinaryMode)
import System.Posix.Temp (mkdtemp)
import System.Process (CreateProcess(..), proc, readCreateProcessWithExitCode)
import System.Timeout (timeout)

main :: IO ()
main = getArgs >>= \args -> case args of
    "--client":rest -> withArgs rest Client.main
    _ -> do
        tmp <- getTemporaryDirectory
        bracket (mkdtemp (tmp </> "cli")) removeDirectoryRecursive check

check :: FilePath -> IO ()
check home = do
    let dir = home </> ".config" </> "mcmonad"
    createDirectoryIfMissing True dir
    bracket (socket AF_UNIX Stream defaultProtocol) close $ \server -> do
        bind server (SockAddrUnix (dir </> "query.sock"))
        listen server 1
        exe <- getExecutablePath
        env0 <- getEnvironment
        let child args = (proc exe ("--client":args)) { env = Just (("HOME",home) : filter ((/= "HOME") . fst) env0) }
            ask args expected name respond ok = do
                let request = readCreateProcessWithExitCode (child args) ""
                done <- newEmptyMVar
                answer <- timeout 8_000_000 $ bracket (forkFinally request (putMVar done)) killThread $ \_ -> do
                    () <- bracket (fst <$> accept server) close $ \peer -> do
                        bracket (socketToHandle peer ReadWriteMode) hClose $ \h -> do
                            hSetBinaryMode h True
                            line <- BS.hGetLine h
                            unless (line == expected) $ fail "Unexpected bytes in the workspace request."
                            respond h
                    takeMVar done >>= either throwIO pure
                unless (maybe False ok answer) $ fail ("Unexpected client result for " ++ name)
            run = ask ["status"] "[\"v1\",\"status\"]"
            reply = "{\"version\":1,\"ok\":true,\"state\":{\"current\":\"one\",\"focused\":null,\"workspaces\":[{\"tag\":\"one\",\"screen\":0,\"windows\":[]}]}}"
            exact = reply <> BS.replicate (1024 * 1024 - 1 - BS.length reply) ' '
            success (status, out, err) =
                status == ExitSuccess && "\"current\":\"one\"" `isInfixOf` out && null err
            failure (status, out, err) =
                status == ExitFailure 1 && null out && "Missing or invalid reply" `isInfixOf` err
        run "empty workspace at the byte limit" (\h -> BS.hPut h (exact <> "\n")) success
        -- Forget the reply to a change. A second attempt would take the
        -- next status request's place in the accept queue.
        ask ["shift", "7", "8", "one", "two"] "[\"v1\",\"shift\",\"7\",\"8\",\"one\",\"two\"]"
            "lost shift reply" (const (pure ())) failure
        run "coalesced replies" (\h -> BS.hPut h (reply <> "\ninvalid\n")) success
        run "one byte over the limit" (\h -> BS.hPut h (exact <> " \n")) failure
        run "fragmented reply" (\h -> do
            BS.hPut h (BS.take 17 reply)
            hFlush h
            threadDelay 20_000
            BS.hPut h (BS.drop 17 reply <> "\n")) success
        run "incompatible version" (\h -> BS.hPut h "{\"version\":2,\"ok\":true}\n") failure
        run "truncated reply" (\h -> BS.hPut h reply) failure
        run "partial JSON" (\h -> BS.hPut h "{\n") failure
        run "no reply" (const (pure ())) failure
