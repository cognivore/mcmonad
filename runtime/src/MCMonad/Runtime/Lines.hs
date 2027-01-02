{-# LANGUAGE LambdaCase #-}

-- | The sole reader of a binary socket. Preserve both a partial line and
-- any bytes read ahead of the newline across all three ways of waiting.
module MCMonad.Runtime.Lines (Reader, new, Wait(..), next, maxLineBytes, tooLong, readSocketReply) where

import Control.Exception (catchJust)
import qualified Data.ByteString as BS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Network.Socket (Socket)
import Network.Socket.ByteString (recv)
import System.IO (Handle, hSetBinaryMode, hWaitForInput)
import System.IO.Error (eofErrorType, isEOFError, mkIOError)

-- SocketServer.maxLineBytes counts payload bytes, excluding the LF.
maxLineBytes, chunkBytes :: Int
maxLineBytes = 8 * 1024 * 1024
chunkBytes = 8192

data Reader = Reader !Handle !(IORef Cursor)
data Cursor = Pending !Prefix | Complete !BS.ByteString !BS.ByteString | TooLong !Int

-- Completed blocks and fragments of the current block, both newest first.
-- Merge tiny reads once per block so even a byte-at-a-time sender cannot
-- leave millions of buffers live. Never rescan the accumulated prefix.
data Prefix = Prefix !Int [BS.ByteString] !Int [BS.ByteString]

empty :: Prefix
empty = Prefix 0 [] 0 []

new :: Handle -> IO Reader
new h = do
    -- Readiness is for bytes, including an incomplete UTF-8 sequence.
    hSetBinaryMode h True
    Reader h <$> newIORef (Pending empty)

data Wait = Block | Poll | Before !Word64

-- | One complete line or a pause. Only the event loop owns the cursor.
-- A failed connection is retired, never resumed at an arbitrary suffix.
next :: Reader -> Wait -> IO (Maybe BS.ByteString)
next (Reader h cursor) wait = go
  where
    go = readIORef cursor >>= \case
        TooLong n -> fail (tooLong n)
        Complete line suffix -> do
            -- A complete line can already be buffered when focus is due.
            deliver <- case wait of
                Before deadline -> (< deadline) <$> getMonotonicTimeNSec
                _ -> pure True
            if not deliver then pure Nothing else do
                writeIORef cursor $! if BS.null suffix then Pending empty else scan empty suffix
                pure (Just line)
        Pending prefix@(Prefix n _ _ _) -> do
            ready <- canRead h wait n
            if not ready then pure Nothing else do
                bytes <- BS.hGetSome h (min chunkBytes (maxLineBytes - n + 1))
                if BS.null bytes then closed n else do
                    writeIORef cursor $! scan prefix bytes
                    go

-- | Single-use connection. The caller's budget includes the LF and can
-- narrow the core's limit. An unfinished line cannot confirm a request.
-- Discard any read-ahead, since the connection ends with this reply.
readSocketReply :: Int -> Socket -> IO (Maybe BS.ByteString)
readSocketReply budget sock = go (Pending empty)
  where
    limit = min budget (maxLineBytes + 1)
    go (Complete line _) = pure (Just line)
    go (Pending prefix@(Prefix n _ _ _)) | n < limit = do
        bytes <- recv sock (min chunkBytes (limit - n))
        if BS.null bytes then pure Nothing else go (scan prefix bytes)
    go _ = pure Nothing

-- The incoming bytes may contain many events. Stop at the first LF and
-- leave the remaining bytes together until this event has been consumed.
scan :: Prefix -> BS.ByteString -> Cursor
scan (Prefix n blocks used pieces) bytes
    | size > maxLineBytes = TooLong size
    | not (BS.null rest)  = Complete (BS.concat (reverse blocks ++ reverse pieces')) (BS.drop 1 rest)
    | used' >= chunkBytes = let !block = BS.concat (reverse pieces')
                            in Pending (Prefix size (block : blocks) 0 [])
    | otherwise           = Pending (Prefix size blocks used' pieces')
  where
    (part, rest) = BS.break (== 10) bytes
    size = n + BS.length part
    used' = used + BS.length part
    pieces' = part : pieces

tooLong :: Int -> String
tooLong n = "Core event exceeds the " ++ show maxLineBytes ++ " byte limit before newline (observed at least "
         ++ show n ++ " bytes). Refusing this input without decoding the payload."

-- Polling at EOF returns the completed batch. A subsequent ordinary or
-- timed read reports the connection loss, including a truncated last line.
canRead :: Handle -> Wait -> Int -> IO Bool
canRead h wait n = case wait of
    Block -> pure True
    Poll -> onEnd (pure False) (hWaitForInput h 0)
    Before deadline -> do
        now <- getMonotonicTimeNSec
        if now >= deadline then pure False else do
            let ms = 1 + (deadline - now - 1) `div` 1_000_000
            -- Darwin's timed wait can defer cancellation until it returns.
            -- Revisit the absolute deadline between short waits so a silent
            -- core cannot delay termination for the entire startup budget.
            ready <- onEnd (closed n) (hWaitForInput h (fromIntegral (min ms 250)))
            if ready then pure True else canRead h wait n
  where
    onEnd action op = catchJust (\e -> if isEOFError e then Just () else Nothing) op (const action)

closed :: Int -> IO a
closed n = ioError $ mkIOError eofErrorType reason Nothing Nothing
  where
    reason
        | n == 0 = "Core closed the socket while waiting for the next event"
        | otherwise = "Core closed the socket before the event newline. Discarded " ++ show n ++ " bytes"
