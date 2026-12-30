{-# LANGUAGE OverloadedStrings #-}

-- Exercise the same single reader as startup, focus timing and burst pairing.
module Main where

import Control.Concurrent (forkFinally, killThread, newEmptyMVar, newMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (bracket, finally, throwIO)
import Control.Monad (forM_, replicateM_, unless)
import qualified Data.ByteString as BS
import Data.List (isInfixOf)
import GHC.Clock (getMonotonicTimeNSec)
import MCMonad.IPC
import Network.Socket
import Network.Socket.ByteString (sendAll)
import System.IO (BufferMode(..), IOMode(..), hClose, hSetBuffering)
import System.IO.Error (isEOFError, tryIOError)
import System.Timeout (timeout)

main :: IO ()
main = do
    bounded "fragmented or coalesced input stalled" fragments
    bounded "timed focus stalled" deadline
    bounded "burst did not yield" bursts
    bounded "malformed input or EOF stalled" failures
    bounded "an 8 MiB event stalled" limits
    putStrLn "Socket fragmentation, deadlines, burst ordering, EOF and size limits passed."

bounded :: String -> IO a -> IO a
bounded label action = timeout 5_000_000 action >>= maybe (fail label) pure

pair :: (Socket -> EventReader -> IO a) -> IO a
pair run = bracket (socketPair AF_UNIX Stream defaultProtocol) release $ \(client, peer) ->
    bracket (socketToHandle client ReadWriteMode) hClose $ \h -> do
        hSetBuffering h LineBuffering
        lock <- newMVar ()
        reader <- newEventReader (Connection h lock)
        run peer reader
  where
    release (client, peer) = close client `finally` close peer

-- An 8 MiB write cannot fit into a kernel socket buffer in one go.
writing :: IO () -> IO a -> IO a
writing send receive = do
    done <- newEmptyMVar
    bracket (forkFinally send (putMVar done)) killThread $ \_ -> do
        result <- receive
        takeMVar done >>= either throwIO pure
        pure result

ready :: BS.ByteString
ready = "{\"event\":\"ready\"}"

expectReady :: EventReader -> IO ()
expectReady reader = readEvent reader >>= \e -> case e of
    Ready -> pure ()
    _ -> fail "Expected a ready event"

fragments :: IO ()
fragments = pair $ \peer reader -> do
    -- Split at every byte, including in the middle of a UTF-8 scalar.
    let line = "{\"event\":\"menu-view-workspace\",\"tag\":\"\xe2\x98\x83\"}"
    forM_ (BS.unpack line) $ \byte -> do
        sendAll peer (BS.singleton byte)
        events <- drainReadyEvents reader
        unless (null events) $ fail "Dispatched a prefix without its newline"
    sendAll peer ("\n" <> ready <> "\n{\"event\":\"window-destroyed\",\"windowId\":42}\n{\"ev")
    events <- drainReadyEvents reader
    case events of
        [MenuViewWorkspace "☃", Ready, WindowDestroyed 42] -> pure ()
        _ -> fail "Coalesced events were lost or reordered"
    sendAll peer ("ent\":\"ready\"}\n" <> ready <> "\n")
    expectReady reader
    expired <- readEventBefore reader 0
    case expired of
        Nothing -> pure ()
        _ -> fail "An expired focus deadline consumed buffered data"
    now <- getMonotonicTimeNSec
    event <- readEventBefore reader (now + 500_000_000)
    case event of
        Just Ready -> pure ()
        _ -> fail "A timed read missed an event already in the reader"

deadline :: IO ()
deadline = pair $ \peer reader -> do
    sendAll peer "{\"event\":"
    now <- getMonotonicTimeNSec
    -- A fresh timeout for every chunk would consume the complete line.
    let trickle = replicateM_ 20 (threadDelay 10_000 >> sendAll peer " ")
    let due = now + 40_000_000
    result <- writing (trickle >> sendAll peer "\"ready\"}\n") $ do
        event <- readEventBefore reader due
        ended <- getMonotonicTimeNSec
        unless (ended >= due) $ fail "The focus read returned before any event or deadline"
        pure event
    case result of
        Nothing -> expectReady reader
        _ -> fail "Partial messages moved the absolute focus deadline"

bursts :: IO ()
bursts = pair $ \peer reader -> do
    sendAll peer (BS.concat (replicate 300 (ready <> "\n")))
    first <- drainReadyEvents reader
    second <- drainReadyEvents reader
    unless (length first == 256 && length second == 44) $
        fail "The burst boundary must leave surplus complete lines for the next batch"

rejected :: Bool -> String -> IO a -> IO ()
rejected eof reason action = do
    result <- tryIOError action
    case result of
        Left err | isEOFError err == eof, reason `isInfixOf` show err,
                   not ("PRIVATE" `isInfixOf` show err) -> pure ()
        _ -> fail ("Missing or unsafe diagnostic for " ++ reason)

failures :: IO ()
failures = do
    pair $ \peer reader -> do
        sendAll peer ("{\"event\":\"hotkey-pressed\",\"hotkeyId\":\"PRIVATE\"}\n" <> ready <> "\n")
        rejected False "Failed to decode core event" (readEvent reader)
        expectReady reader
    pair $ \peer reader -> do
        sendAll peer (ready <> "\n")
        shutdown peer ShutdownSend
        events <- drainReadyEvents reader
        case events of
            [Ready] -> pure ()
            _ -> fail "The last complete event was lost at EOF"
        rejected True "next event" (readEvent reader)
    pair $ \peer reader -> do
        -- Valid JSON without its newline is still truncated.
        sendAll peer "{\"event\":\"PRIVATE\"}"
        shutdown peer ShutdownSend
        now <- getMonotonicTimeNSec
        rejected True "before the event newline" (readEventBefore reader (now + 500_000_000))

limits :: IO ()
limits = do
    let limit = 8 * 1024 * 1024
        exact = ready <> BS.replicate (limit - BS.length ready) 32
    case decodeEvent (exact <> " ") of
        Left err | "8388608 byte limit" `isInfixOf` err -> pure ()
        _ -> fail "The direct event decoder accepted a payload beyond the socket limit"
    pair $ \peer reader -> do
        writing (sendAll peer (exact <> "\n" <> ready <> "\n")) (expectReady reader)
        expectReady reader
    forM_ [" ", " \n"] $ \suffix -> pair $ \peer reader -> do
        writing (sendAll peer (exact <> suffix)) $
            rejected False "8388608 byte limit" (readEvent reader)
        -- A caller catching the error cannot treat an overlong line's tail as a new event.
        rejected False "8388608 byte limit" (drainReadyEvents reader)
