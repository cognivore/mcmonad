-- | A single publisher (the event loop), several flushers and one file lock.
module MCMonad.Runtime.Snapshot
    ( Writer(..), Timing(..), publish, flush, writeNow
    , due, saveThrottleSeconds
    ) where

import Control.Exception (mask, onException)
import Control.Monad (unless)
import Data.IORef
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime)

-- | Run a critical section and write one snapshot within it. The same
-- serialiser must protect all users of the two state files.
data Writer a = Writer (IO () -> IO ()) (a -> IO ())

data Timing = Immediate | Deferred (IORef Bool) (IO () -> IO ())

saveThrottleSeconds :: NominalDiffTime
saveThrottleSeconds = 0.25

due :: UTCTime -> Maybe UTCTime -> Bool
due now = maybe True ((>= saveThrottleSeconds) . diffUTCTime now)

-- | Compatibility entry point for an explicit standalone save.
writeNow :: Writer a -> a -> IO ()
writeNow (Writer serialise store) = serialise . store

publish :: Writer a -> IORef (Maybe a) -> Timing -> a -> IO ()
publish writer latest timing snapshot = do
    atomicWriteIORef latest (Just snapshot)
    case timing of
        Immediate -> flush writer latest
        Deferred armed enqueue -> mask $ \restore -> do
            waiting <- atomicModifyIORef' armed (\old -> (True, old))
            let disarm = atomicWriteIORef armed False
            unless waiting $
                onException (enqueue (restore (flushAfter writer latest disarm))) disarm

flush :: Writer a -> IORef (Maybe a) -> IO ()
flush writer latest = flushAfter writer latest (pure ())

-- | Choose the revision *inside* the writer lock. Otherwise a worker can
-- copy an old mirror, lose the lock race to a timer save, then undo it.
-- Disarm before the read so a later publication can queue another flush.
flushAfter :: Writer a -> IORef (Maybe a) -> IO () -> IO ()
flushAfter (Writer serialise store) latest prepare = serialise $ do
    prepare
    readIORef latest >>= mapM_ store
