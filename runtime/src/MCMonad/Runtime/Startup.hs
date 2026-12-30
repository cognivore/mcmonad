-- | The brain must finish the handshake before any deferred input can
-- safely run. An incomplete handshake retires the entire connection.
module MCMonad.Runtime.Startup
    ( openCore, verifyOwner, Stage(..), Failure(..), Limit(..)
    , waitForEvent, waitUntil, eventLimit, byteLimit
    ) where

import Control.Exception (Exception, bracketOnError, throwIO)
import qualified Data.ByteString as BS
import Data.Word (Word64)
import Foreign.C.Types (CUInt)
import GHC.Clock (getMonotonicTimeNSec)
import qualified MCMonad.Runtime.Lines as Lines
import Network.Socket (Socket, close, getPeerCredential, socketToHandle, withFdSocket)
import System.IO (BufferMode(LineBuffering), Handle, IOMode(ReadWriteMode), hClose, hSetBuffering)
import System.Posix.IO (FdOption(CloseOnExec), setFdOption)

-- | getPeerCredential uses getpeereid on Darwin and SO_PEERCRED on Linux.
-- Check the connected Unix socket before turning it into a protocol handle.
openCore :: CUInt -> IO Socket -> (Socket -> IO ()) -> IO Handle
openCore owner acquire dial = bracketOnError acquire close $ \sock -> do
    -- On Darwin the descriptor can survive executeFile. The daemon will
    -- not accept the new image while that old connection is still open.
    withFdSocket sock $ \fd -> setFdOption (fromIntegral fd) CloseOnExec True
    dial sock
    (_, peer, _) <- getPeerCredential sock
    verifyOwner owner peer
    bracketOnError (socketToHandle sock ReadWriteMode) hClose $ \handle -> do
        hSetBuffering handle LineBuffering
        pure handle

verifyOwner :: CUInt -> Maybe CUInt -> IO ()
verifyOwner _ Nothing = throwIO UnverifiedPeer
verifyOwner owner (Just uid)
    | uid == owner = pure ()
    | otherwise = throwIO DifferentUser

data Stage = Greeting | Screens | Windows deriving (Eq, Show)
data Limit = Time | Events | Bytes deriving (Eq, Show)
data Failure = UnverifiedPeer | DifferentUser | Exhausted Stage Limit Int Int
    deriving Eq
instance Exception Failure

instance Show Failure where
    show UnverifiedPeer =
        "Could not verify the core socket owner. No commands sent. Check the local daemon and restart."
    show DifferentUser =
        "The core socket belongs to another user. No commands sent. Start the daemon as the current user."
    show (Exhausted stage limit events bytes) =
        "Core startup stopped waiting for " ++ reply ++ " after " ++ show events
        ++ " unrelated events (" ++ show bytes ++ " wire bytes). Reached the " ++ bound
        ++ " limit. No events replayed. Check the daemon and reconnect."
      where
        reply = case stage of
            Greeting -> "the ready event"
            Screens -> "the screen list"
            Windows -> "the window list"
        bound = case limit of
            Time -> show (seconds stage) ++ " second"
            Events -> show eventLimit ++ " event"
            Bytes -> show byteLimit ++ " byte"

-- Allow several Swift outbox bursts or two maximum-size frames per stage.
-- The awaited reply itself is subject to the existing single-frame limit.
eventLimit, byteLimit :: Int
eventLimit = 4096
byteLimit = 2 * (Lines.maxLineBytes + 1)

-- Window enumeration can wait on AX across many applications and retry
-- an empty result. A partial line or an unrelated event buys no extra time.
seconds :: Stage -> Word64
seconds Windows = 120
seconds _ = 30

type Decode event = BS.ByteString -> IO event

waitForEvent :: Stage -> Lines.Reader -> Decode event -> (event -> Maybe a) -> IO (a, [event])
waitForEvent stage reader decode pick = do
    now <- getMonotonicTimeNSec
    waitUntil stage (now + seconds stage * 1_000_000_000) reader decode pick

waitUntil :: Stage -> Word64 -> Lines.Reader -> Decode event -> (event -> Maybe a) -> IO (a, [event])
waitUntil stage deadline reader decode pick = go 0 0 []
  where
    go !count !bytes pending = do
        incoming <- Lines.next reader (Lines.Before deadline)
        line <- maybe (throwIO (Exhausted stage Time count bytes)) pure incoming
        event <- decode line
        now <- getMonotonicTimeNSec
        -- Charge the original line and its LF, including any ignored fields.
        -- Buffered bytes beyond the LF belong to the next event.
        let n = count + 1
            total = bytes + BS.length line + 1
        case pick event of
            _ | now >= deadline -> throwIO (Exhausted stage Time count bytes)
            Just answer -> pure (answer, reverse pending)
            Nothing
                | n > eventLimit -> throwIO (Exhausted stage Events n total)
                | total > byteLimit -> throwIO (Exhausted stage Bytes n total)
                | otherwise -> go n total (event : pending)
