{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

-- Exercise the same single reader as startup, focus timing and burst pairing.
module Main where

import Control.Concurrent (forkFinally, killThread, newEmptyMVar, newMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (bracket, finally, throwIO, try)
import Control.Monad (forM_, replicateM_, unless)
import qualified Data.ByteString as BS
import Data.List (isInfixOf)
import GHC.Clock (getMonotonicTimeNSec)
import "mcmonad-runtime" MCMonad.IPC
import qualified MCMonad.Runtime.Lines as Lines
import qualified MCMonad.Runtime.Startup as Startup
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.IO (BufferMode(..), Handle, IOMode(..), hClose, hSetBuffering)
import System.IO.Error (isEOFError, tryIOError)
import System.Timeout (timeout)

main :: IO ()
main = do
    bounded "invalid input or missing displays stalled" admission
    bounded "one-shot reply read past its limit" replies
    bounded "fragmented or coalesced input stalled" fragments
    bounded "timed focus stalled" deadline
    bounded "burst did not yield" bursts
    bounded "malformed input or EOF stalled" failures
    bounded "an 8 MiB event stalled" limits
    bounded "peer ownership or cleanup stalled" peers
    bounded "silent startup ignored cancellation" cancellation
    bounded "interleaved startup stalled" interleaved
    forM_ stages (uncurry handshakeLimits)
    putStrLn "Core peer checks and startup event, byte and time limits passed."
    putStrLn "Socket fragmentation, deadlines, burst ordering, EOF and size limits passed."

bounded :: String -> IO a -> IO a
bounded label action = timeout 5_000_000 action >>= maybe (fail label) pure

startupFailure :: Startup.Failure -> IO a -> IO ()
startupFailure expected action = do
    result <- try action
    case result of
        Left actual | actual == expected -> pure ()
                    | otherwise -> fail ("Wrong startup failure. " ++ show actual)
        Right _ -> fail ("Missing startup failure. " ++ show expected)

peers :: IO ()
peers = do
    startupFailure Startup.UnverifiedPeer (Startup.verifyOwner 0 Nothing)
    -- The synthetic dial sees the real peer credentials of a Unix stream.
    -- EOF on the other end witnesses closure without waiting for GC.
    let check run = bracket (socketPair AF_UNIX Stream defaultProtocol)
            (\(client, peer) -> close client `finally` close peer) $ \(client, peer) -> do
                (_, Just uid, _) <- getPeerCredential client
                _ <- run uid client
                bytes <- recv peer 1
                unless (BS.null bytes) $ fail "Unverified connection sent data before closing"
    check $ \uid client -> bracket
        (Startup.openCore uid (pure client) (const (pure ()))) hClose (const (pure ()))
    check $ \uid client -> startupFailure Startup.DifferentUser $
        Startup.openCore (if uid == 0 then 1 else 0) (pure client) (const (pure ()))
    check $ \uid client -> rejected False "simulated failure" $
        Startup.openCore uid (pure client) (const (fail "simulated failure"))

stages :: [(Startup.Stage, BS.ByteString)]
stages =
    [ (Startup.Greeting, ready)
    , (Startup.Screens, "{\"response\":\"screens\",\"screens\":[]}")
    , (Startup.Windows, "{\"response\":\"windows\",\"windows\":[]}")
    ]

pick :: Startup.Stage -> Event -> Maybe ()
pick Startup.Greeting Ready = Just ()
pick Startup.Screens (QueryScreensResponse []) = Just ()
pick Startup.Screens (ScreensChanged []) = Just ()
pick Startup.Windows (QueryWindowsResponse []) = Just ()
pick _ _ = Nothing

admission :: IO ()
admission = do
    let frame x w = "{\"x\":" <> x <> ",\"y\":-20,\"w\":" <> w <> ",\"h\":100}"
        info wid pid bounds = "{\"windowId\":" <> wid <> ",\"pid\":" <> pid
                         <> ",\"frame\":" <> bounds <> ",\"extra\":\"PRIVATE\"}"
        windows items = "{\"response\":\"windows\",\"windows\":[" <> BS.intercalate "," items <> "]}"
        rect = frame "-100" "0"
        live = info "4294967295" "42" rect
        display r = "{\"screenId\":0,\"role\":\"primary\",\"frame\":" <> r <> "}"
        screen = display (frame "0" "100")
        displays items = "{\"event\":\"screens-changed\",\"screens\":[" <> BS.intercalate "," items <> "]}"
    case decodeEvent (windows [live]) of
        Right (QueryWindowsResponse [wi])
            | wiWindowId wi == maxBound && wiHasCloseButton wi && wiHasFullscreenButton wi
            , not (wiIsDialog wi || wiIsFixedSize wi) -> pure ()
        _ -> fail "Lost v20 defaults, a high window ID, or a legitimate zero-width tile"
    forM_ [ "{\"event\":\"ready\"}", "{\"event\":\"ready\",\"protocolVersion\":21}"
          , windows [live, live], windows [live, info "4294967295" "43" rect]
          , windows [info "0" "42" rect], windows [info "2" "-1" rect]
          , windows [info "2" "42" (frame "0" "-1")]
          , windows [info "2" "42" (frame "1e308" "1e308")]
          , displays [screen, screen], displays [display rect]
          ] $ \bad -> pair $ \peer reader -> do
        sendAll peer (bad <> "\n" <> ready <> "\n")
        rejected False "Failed to decode core event" (readEvent reader)
        expectReady reader
    forM_ ["timer-start", "timer-snooze"] $ \verb -> do
        let sent value = "{\"event\":\"" <> verb <> "\",\"seconds\":" <> value
                      <> ",\"label\":\"PRIVATE\",\"workspace\":\"1\"}\n"
        forM_ ["null","1e309","1e100","9223372036854775808","0","-1"] $ \seconds ->
            pair $ \peer reader -> do
                sendAll peer (sent seconds <> ready <> "\n")
                rejected False "Failed to decode core event" (readEvent reader)
                expectReady reader
        pair $ \peer reader -> do
            sendAll peer (sent "0.5")
            event <- readEvent reader
            case event of
                TimerStart 0.5 "PRIVATE" | verb == "timer-start" -> pure ()
                TimerSnooze 0.5 "PRIVATE" "1" | verb == "timer-snooze" -> pure ()
                _ -> fail "The timer reader lost a supported fractional interval"
    pair $ \peer reader -> do
        sendAll peer (displays [] <> "\n" <> displays [screen] <> "\n")
        result <- awaitScreens reader
        case result of
            ([sc], [ScreensChanged []]) | siScreenId sc == 0 -> pure ()
            _ -> fail "A transient empty display list became the startup desktop"

interleaved :: IO ()
interleaved = do
    run response "" 1 $ \case
        [WindowDestroyed 3, WindowDestroyed 4] -> True
        _ -> False
    run initial response 2 $ \case
        [WindowDestroyed 3, QueryScreensResponse [screen], WindowDestroyed 4] -> siScreenId screen == 1
        _ -> False
    run response change 1 $ \case
        [WindowDestroyed 3, ScreensChanged [screen], WindowDestroyed 4] -> siScreenId screen == 3
        _ -> False
  where
    screens n = ",\"screens\":[{\"screenId\":" <> n
             <> ",\"role\":\"primary\",\"frame\":{\"x\":0,\"y\":0,\"w\":800,\"h\":600}}]}\n"
    response = "{\"response\":\"screens\"" <> screens "1"
    initial  = "{\"event\":\"screens-changed\"" <> screens "2"
    change   = "{\"event\":\"screens-changed\"" <> screens "3"
    destroy n = "{\"event\":\"window-destroyed\",\"windowId\":" <> n <> "}\n"
    run first later expected matches = pair $ \peer reader -> do
        sendAll peer $ destroy "1" <> ready <> "\n" <> destroy "2" <> first
                    <> destroy "3" <> later <> destroy "4"
                    <> "{\"response\":\"windows\",\"windows\":[]}\n" <> destroy "5"
        shutdown peer ShutdownSend
        before <- awaitReady reader
        (displays, middle) <- awaitScreens reader
        (_, after) <- awaitWindows reader
        tailEvent <- readEvent reader
        unless (map siScreenId displays == [expected]) $ fail "Wrong initial display response"
        case (before, middle, tailEvent) of
            ([WindowDestroyed 1], [WindowDestroyed 2], WindowDestroyed 5) | matches after -> pure ()
            _ -> fail "A startup projection dropped, reordered or over-read an event"

cancellation :: IO ()
cancellation = pairWith Lines.new $ \_ reader -> do
    now <- getMonotonicTimeNSec
    result <- timeout 50_000 (Lines.next reader (Lines.Before (now + 3_000_000_000)))
    ended <- getMonotonicTimeNSec
    unless (result == Nothing && ended < now + 2_000_000_000) $
        fail "A silent core held up cancellation until the full startup deadline"

handshakeLimits :: Startup.Stage -> BS.ByteString -> IO ()
handshakeLimits stage response = do
    let count = Startup.eventLimit
        bytes = Startup.byteLimit
        small = "{}\n"
        large = BS.replicate (bytes `div` 2 - 3) 32 <> small
        many = BS.concat (replicate count small)
        decode = either fail pure . decodeEvent
        takeReply reader = Startup.waitForEvent stage reader decode (pick stage)
        fits prefix expected = pairWith Lines.new $ \peer reader -> do
            (_, queued) <- writing (sendAll peer (prefix <> response <> "\n")) (takeReply reader)
            unless (length queued == expected) $ fail "The exact handshake limit lost a deferred event"
        exceeds prefix bound n size = pairWith Lines.new $ \peer reader ->
            writing (sendAll peer prefix) $
                startupFailure (Startup.Exhausted stage bound n size) (takeReply reader)
        check scenario = bounded (show stage ++ " stalled at " ++ scenario)
    check "exact event limit" $ fits many count
    check "event overflow" $ exceeds (many <> small) Startup.Events (count + 1) (3 * (count + 1))
    check "exact byte limit" $ fits (large <> large) 2
    check "byte overflow" $ exceeds (large <> BS.drop 2 large <> small) Startup.Bytes 3 (bytes + 1)
    check "partial line deadline" $ pairWith Lines.new $ \peer reader -> do
        sendAll peer (small <> "{\"event\":\"PRIVATE")
        now <- getMonotonicTimeNSec
        let due = now + 100_000_000
        startupFailure (Startup.Exhausted stage Startup.Time 1 3) $
            Startup.waitUntil stage due reader decode (pick stage)
        ended <- getMonotonicTimeNSec
        unless (ended >= due) $ fail "Startup timed out before its deadline"

pair :: (Socket -> EventReader -> IO a) -> IO a
pair = pairWith $ \h -> newMVar () >>= newEventReader . Connection h

pairWith :: (Handle -> IO reader) -> (Socket -> reader -> IO a) -> IO a
pairWith open run = bracket (socketPair AF_UNIX Stream defaultProtocol) release $ \(client, peer) ->
    bracket (socketToHandle client ReadWriteMode) hClose $ \h -> do
        hSetBuffering h LineBuffering
        reader <- open h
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
ready = "{\"event\":\"ready\",\"protocolVersion\":22}"

expectReady :: EventReader -> IO ()
expectReady reader = readEvent reader >>= \e -> case e of
    Ready -> pure ()
    _ -> fail "Expected a ready event"

replies :: IO ()
replies = do
    let check budget send expected = bracket (socketPair AF_UNIX Stream defaultProtocol)
            (\(client, peer) -> close client `finally` close peer) $ \(client, peer) -> do
                result <- writing (send peer) (readSocketReply budget client)
                unless (result == expected) $ fail ("Wrong reply with a budget of " ++ show budget)
        write bytes peer = sendAll peer bytes
    check 0 (const (pure ())) Nothing
    check (-1) (const (pure ())) Nothing
    check 1 (write "\n") (Just "")
    check 2 (write "a\nb\n") (Just "a")
    check 4 (write "abcd") Nothing  -- no EOF to rescue an off-by-one
    check 4 (\s -> sendAll s "ab" >> shutdown s ShutdownSend) Nothing
    check 20_001 (\s -> replicateM_ 20_000 (sendAll s "x") >> sendAll s "\n")
        (Just (BS.replicate 20_000 120))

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
    sendAll peer ("ent\":\"ready\",\"protocolVersion\":22}\n" <> ready <> "\n")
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
    result <- writing (trickle >> sendAll peer "\"ready\",\"protocolVersion\":22}\n") $ do
        event <- readEventBefore reader due
        ended <- getMonotonicTimeNSec
        unless (ended >= due) $ fail "The focus read returned before any event or deadline"
        pure event
    case result of
        Nothing -> expectReady reader
        _ -> fail "Partial messages moved the absolute focus deadline"

bursts :: IO ()
bursts = pair $ \peer reader -> do
    -- Keep the burst below the Darwin socket buffer. It must already be
    -- available when the nonblocking drain starts, including the last line.
    sendAll peer (BS.concat (replicate 299 "{\"event\":\"unknown\"}\n") <> ready <> "\n")
    first <- drainReadyEvents reader
    second <- drainReadyEvents reader
    case reverse second of
        Ready:rest | length first == 256 && length rest == 43 -> pure ()
        _ -> fail "The burst boundary must leave surplus complete lines for the next batch"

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
