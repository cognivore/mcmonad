{-# LANGUAGE TypeApplications #-}
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad (foldM, forM_, unless, void, when)
import Data.IORef
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import qualified MCMonad.Runtime.Action as Action
import qualified MCMonad.Runtime.Queries as Queries
import qualified MCMonad.Runtime.Snapshot as Snapshot
import System.Exit (ExitCode(..))
import System.Timeout (timeout)

main :: IO ()
main = do
    -- Only a deadlock watchdog. All scheduling uses explicit handshakes.
    result <- timeout 10000000 checks
    unless (result == Just ()) $ fail "A snapshot worker failed to reach its next barrier in 10s."

checks :: IO ()
checks = do
    lateWorker
    rearm
    stopDuringHook
    exceptionBoundaries
    focusRequests

-- The session owns issued IDs. Restoring a hook's old table discards
-- its continuation but cannot create a second owner of its request.
focusRequests :: IO ()
focusRequests = do
    start <- Queries.new
    let register table value = Queries.register Queries.Once value table >>= either (fail . show) pure
    (aborted, _) <- register start (0 :: Int)
    (first, one) <- register start 1
    unless (first > aborted && fst (Queries.finish aborted one) == Nothing) $
        fail "A callback inherited an abandoned request ID"
    full <- foldM (\table n -> snd <$> register table n) one [2..256]
    extra <- Queries.register Queries.Once 257 full
    case extra of
        Left Queries.Full -> pure ()
        _ -> fail "The focus request limit failed to protect pending callbacks"
    let (found, remaining) = Queries.finish first full
    unless (found == Just (Queries.Once, 1) && fst (Queries.finish first remaining) == Nothing) $
        fail "An outstanding request must be returned exactly once"
    (next, more) <- register remaining 257
    unless (next > first && fst (Queries.finish next more) == Just (Queries.Once, 257)) $
        fail "Finishing one focus request must admit one new request"

-- Pause a delayed writer just before it can enter the critical section.
-- A timer save can complete in that gap. Resuming the older worker must
-- never roll the file back, even if shutdown also flushed it.
lateWorker :: IO ()
lateWorker = do
    foreground <- myThreadId
    paused <- newEmptyMVar
    resume <- newEmptyMVar
    done <- newEmptyMVar
    pending <- newEmptyMVar
    lock <- newMVar ()
    latest <- newIORef Nothing
    armed <- newIORef False
    writes <- newIORef ([] :: [Int])
    let serialise work = do
            actor <- myThreadId
            when (actor /= foreground) $ putMVar paused () >> takeMVar resume
            withMVar lock (const work)
        writer = Snapshot.Writer serialise (\n -> modifyIORef' writes (n :))
        save = Snapshot.publish writer latest
    save Snapshot.Immediate 1
    save (Snapshot.Deferred armed (putMVar pending)) 2
    worker <- takeMVar pending
    _ <- forkFinally worker (putMVar done)
    takeMVar paused
    save Snapshot.Immediate 3
    Snapshot.flush writer latest
    putMVar resume ()
    takeMVar done >>= either throwIO pure
    observed <- reverse <$> readIORef writes
    unless (observed == [1,3,3,3]) $
        fail ("A delayed save overwrote a newer revision. Expected [1,3,3,3], got " ++ show observed)

-- While the worker holds the file lock a later edit can be throttled.
-- It must arm the next worker even though the first write is unfinished.
rearm :: IO ()
rearm = do
    let time = posixSecondsToUTCTime
        due = Snapshot.due
    unless (due (time 0) Nothing && not (due (time 0.249) (Just (time 0)))
            && due (time 0.250) (Just (time 0))) $
        fail "First save or 250ms throttle boundary changed."
    latest <- newIORef Nothing
    armed <- newIORef False
    pending <- newEmptyMVar
    lock <- newMVar ()
    writing <- newEmptyMVar
    release <- newEmptyMVar
    done <- newEmptyMVar
    writes <- newIORef ([] :: [Int])
    foreground <- myThreadId
    let store n = do
            actor <- myThreadId
            when (actor /= foreground) $ putMVar writing () >> takeMVar release
            modifyIORef' writes (n :)
        writer = Snapshot.Writer (withMVar lock . const) store
        save = Snapshot.publish writer latest
        deferred = Snapshot.Deferred armed (putMVar pending)
    Snapshot.flush writer latest
    save Snapshot.Immediate 1
    failed <- try @ExitCode (save (Snapshot.Deferred armed (\_ -> throwIO (ExitFailure 2))) 2)
    stuck <- readIORef armed
    unless (failed == Left (ExitFailure 2) && not stuck) $
        fail "Failed scheduling lost its cause or prevented a later save from arming."
    save deferred 2
    save Snapshot.Immediate 3
    work <- takeMVar pending
    _ <- forkFinally work (putMVar done)
    takeMVar writing
    save deferred 4
    putMVar release ()
    takeMVar done >>= either throwIO pure
    takeMVar pending >>= id
    observed <- reverse <$> readIORef writes
    unless (observed == [1,3,3,4]) $
        fail ("Expected both workers to drain the latest mirror. Observed " ++ show observed)

data Outcome = Continued | Flushed deriving (Eq, Show)

-- The old launcher delivered ExitSuccess, indistinguishable from a hook
-- calling exitSuccess. Deliver both stop mechanisms at the same gate.
stopDuringHook :: IO ()
stopDuringHook = do
    old <- probe (\target -> throwTo target ExitSuccess)
    new <- probe Action.requestStop
    unless (old == (Continued, Nothing) && new == (Flushed, Just 2)) $
        fail ("Expected the typed stop to reach finalization. Old/new receipts " ++ show (old, new))
    putStrLn "ExitSuccess resumed dispatch. StopRequested flushed revision 2 and stopped dispatch."
  where
    probe :: (ThreadId -> IO ()) -> IO (Outcome, Maybe Int)
    probe stop = do
        latest <- newIORef Nothing
        disk <- newIORef (Nothing :: Maybe Int)
        armed <- newIORef False
        pending <- newEmptyMVar
        lock <- newMVar ()
        entered <- newEmptyMVar
        blocked <- newEmptyMVar
        first <- newEmptyMVar
        done <- newEmptyMVar
        let writer = Snapshot.Writer (withMVar lock . const) (writeIORef disk . Just)
            hook = putMVar entered () >> takeMVar blocked
            loop = do
                Action.orElse (Action.orElse hook (pure ())) (pure ())
                putMVar first Continued
                takeMVar blocked
            flush = Snapshot.flush writer latest >> void (tryPutMVar first Flushed)
        Snapshot.publish writer latest (Snapshot.Deferred armed (putMVar pending)) 2
        target <- forkFinally (Action.runUntilStopped loop flush) (putMVar done)
        takeMVar entered
        stop target
        outcome <- takeMVar first
        state <- readIORef disk
        when (outcome == Continued) $ putMVar blocked ()
        takeMVar done >>= either throwIO pure
        pure (outcome, state)

exceptionBoundaries :: IO ()
exceptionBoundaries = do
    forM_ [throwIO ExitSuccess, throwIO (ExitFailure 1), fail "hook failed"] $ \hook -> do
        recovered <- Action.orElse hook (pure True)
        unless recovered $ fail "An ordinary hook failure escaped recovery."
    killed <- try @AsyncException (Action.orElse (throwIO ThreadKilled) (pure ()))
    unless (killed == Left ThreadKilled) $ fail "Hook fallback swallowed ThreadKilled."
    let run = Action.runUntilStopped
        primary = throwIO (ExitFailure 1)
        secondary = throwIO (ExitFailure 2)
    loopOnly <- try @ExitCode (run primary (pure ()))
    flushOnly <- try @ExitCode (run (pure ()) secondary)
    both <- try @Action.FailedShutdown (run primary secondary)
    case both of
        Left (Action.FailedShutdown a b)
            | loopOnly == Left (ExitFailure 1), flushOnly == Left (ExitFailure 2)
            , fromException a == Just (ExitFailure 1), fromException b == Just (ExitFailure 2) ->
                putStrLn "Hook recovery, asynchronous cancellation and both shutdown failures preserved."
        _ -> fail "Shutdown lost or swapped the original event-loop and cleanup failure."
