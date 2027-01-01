-- | Transport and compatibility exports for the two directions of the wire protocol.
module MCMonad.IPC
    ( -- * Connection
      Connection(..)
    , connectToCore
      -- * Sending and receiving
    , sendCommand, sendToCore
    , EventReader, newEventReader
    , readEvent, readEventBefore
    , awaitReady, awaitScreens, awaitWindows
    , decodeEvent
    , eventLogSummary
    , drainReadyEvents
      -- * Command types (Haskell -> Swift)
    , Command(..)
    , LinkNotice(..), LinkPlan(..)
    , FrameAssignment(..)
    , HotkeySpec(..)
      -- * Overlay/menu snapshot
    , OverlaySnapshot(..)
    , OverlayScreenEntry(..)
    , OverlayHiddenWorkspace(..)
    , OverlayIgnoredWindow(..)
    , OverlayWindowEntry(..)
      -- * Event types (Swift -> Haskell)
    , Event(..)
    , parseIgnoredFact
    , WindowInfo(..)
    , ScreenInfo(..)
      -- * Metadata helpers
    , metadataFromInfo
      -- * Protocol versioning
    , protocolVersion
    ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (withMVar, newMVar)
import Control.Exception (IOException, try)
import qualified Data.Aeson as Aeson
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Word (Word64, Word8)
import Network.Socket
import System.Directory (getHomeDirectory)
import System.FilePath ((</>))
import System.IO (hFlush)
import System.IO.Error (ioeGetErrorType)
import System.Posix.User (getEffectiveUserID)


import MCMonad.Core (Connection(..), M, io, logTS, withConnection)
import qualified MCMonad.Runtime.Lines as Lines
import qualified MCMonad.Runtime.Startup as Startup
import MCMonad.Wire.Command
import MCMonad.Wire.Event

-- | Connect to the mcmonad-core Unix domain socket at
-- @~\/.config\/mcmonad\/core.sock@.  Retries with exponential backoff
-- (up to ~30 s between attempts) so the Haskell side can start before
-- mcmonad-core has created its socket.
connectToCore :: IO Connection
connectToCore = do
    home <- getHomeDirectory
    owner <- getEffectiveUserID
    lock <- newMVar ()
    let address = SockAddrUnix (home </> ".config" </> "mcmonad" </> "core.sock")
        acquire = Startup.openCore (fromIntegral owner) (socket AF_UNIX Stream defaultProtocol)
                                   (\sock -> connect sock address)
    handle <- go acquire 500_000
    pure (Connection handle lock)
  where
    maxDelay = 30 * 1000 * 1000  -- 30 s ceiling

    -- Retry unavailable sockets. A missing or different peer identity
    -- fails startup instead of waiting indefinitely on the wrong daemon.
    go acquire delay = do
        result <- try @IOException acquire
        case result of
            Right handle -> pure handle
            Left err   -> do
                logTS $
                    "mcmonad: waiting for core socket (" ++ show (ioeGetErrorType err) ++ "), retrying in "
                    ++ show (delay `div` 1000) ++ "ms"
                threadDelay delay
                go acquire (min (delay * 2) maxDelay)

-- | Actions use the connection of the session interpreting them.
-- Startup can still use 'sendCommand' before the session exists.
sendToCore :: Command -> M ()
sendToCore command = withConnection $ \conn -> io (sendCommand conn command)

-- | Send a command to the Swift daemon as a JSON line.
sendCommand :: Connection -> Command -> IO ()
sendCommand conn cmd = do
    let encoded = LBS.toStrict (Aeson.encode cmd) <> BS.singleton newline
    withMVar (connLock conn) $ \() -> do
        -- We use the handle for sending as well to keep things simple.
        -- The lock ensures only one writer at a time.
        BS.hPut (connHandle conn) encoded
        hFlush (connHandle conn)
  where
    newline :: Word8
    newline = 0x0A

-- | Allocate once per connection, before the handshake. Keep the reader
-- on the event loop and share only the connection with concurrent writers.
newtype EventReader = EventReader Lines.Reader

newEventReader :: Connection -> IO EventReader
newEventReader = fmap EventReader . Lines.new . connHandle

-- | Wait for a complete event. A malformed frame or socket loss ends the run.
readEvent :: EventReader -> IO Event
readEvent reader@(EventReader input) =
    Lines.next input Lines.Block >>= maybe (readEvent reader) parseEvent

-- | The deadline is absolute, in monotonic nanoseconds. A pause preserves
-- every input byte for the next read, including a split multibyte character.
readEventBefore :: EventReader -> Word64 -> IO (Maybe Event)
readEventBefore (EventReader input) deadline =
    Lines.next input (Lines.Before deadline) >>= traverse parseEvent

-- | Keep each intervening event for replay once the desktop exists.
awaitReady :: EventReader -> IO [Event]
awaitReady (EventReader input) = snd <$> Startup.waitForEvent Startup.Greeting input parseEvent pick
  where
    pick Ready = Just ()
    pick _ = Nothing

-- | Either the initial display notification or the explicit query response
-- can arrive first. Preserve later changes in their original stream order.
awaitScreens :: EventReader -> IO ([ScreenInfo], [Event])
awaitScreens (EventReader input) = Startup.waitForEvent Startup.Screens input parseEvent pick
  where
    -- A display reconfiguration can briefly leave the daemon without a
    -- screen. Preserve that notification but never build an empty StackSet.
    pick (ScreensChanged screens@(_:_)) = Just screens
    pick (QueryScreensResponse screens@(_:_)) = Just screens
    pick _ = Nothing

awaitWindows :: EventReader -> IO ([WindowInfo], [Event])
awaitWindows (EventReader input) = Startup.waitForEvent Startup.Windows input parseEvent pick
  where
    pick (QueryWindowsResponse windows) = Just windows
    pick _ = Nothing

parseEvent :: BS.ByteString -> IO Event
parseEvent = either fail pure . decodeEvent

-- | Parser diagnostics can quote field values too. Keep the operation and
-- byte count, explicitly withhold both payload and parser text from logs.
decodeEvent :: BS.ByteString -> Either String Event
decodeEvent line | BS.length line > Lines.maxLineBytes = Left (Lines.tooLong (BS.length line))
decodeEvent line =
    case Aeson.eitherDecodeStrict' line of
        Left _ -> Left $ "Failed to decode core event (" ++ show (BS.length line)
                      ++ " bytes). Expected a v" ++ show protocolVersion
                      ++ " message with valid fields and unambiguous IDs. "
                      ++ "Check that both apps match. Payload and parser details withheld for privacy."
        Right evt -> Right evt

-- | Keep one burst finite even if the daemon sends events continuously.
-- Stop after 256 events or a full line budget. Later reads pick up exactly
-- where the batch stopped, including an unfinished event.
drainReadyEvents :: EventReader -> IO [Event]
drainReadyEvents (EventReader input) = go 256 Lines.maxLineBytes []
  where
    go :: Int -> Int -> [Event] -> IO [Event]
    go count bytes acc
        | count == 0 || bytes <= 0 = pure (reverse acc)
        | otherwise = do
            line <- Lines.next input Lines.Poll
            case line of
                Nothing -> pure (reverse acc)
                Just payload -> do
                    event <- parseEvent payload
                    go (count - 1) (bytes - BS.length payload - 1) (event : acc)
