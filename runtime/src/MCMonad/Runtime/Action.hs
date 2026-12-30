-- | A hook may fail, including via exitSuccess. Only the launcher owns
-- this asynchronous stop request and the event loop's final save.
module MCMonad.Runtime.Action
    ( orElse, requestStop, runUntilStopped, FailedShutdown(..) ) where

import Control.Concurrent (ThreadId)
import Control.Exception

data StopRequested = StopRequested deriving Show
instance Exception StopRequested where
    toException = asyncExceptionToException
    fromException = asyncExceptionFromException

requestStop :: ThreadId -> IO ()
requestStop target = throwTo target StopRequested

orElse :: IO a -> IO a -> IO a
orElse action fallback = catchJust recoverable action (const fallback)
  where
    recoverable e = case fromException e :: Maybe SomeAsyncException of
        Just _  -> Nothing
        Nothing -> Just ()

-- A failed cleanup must not discard the original exception.
data FailedShutdown = FailedShutdown SomeException SomeException
instance Show FailedShutdown where
    show _ = "The event loop and the final save both failed. Check the saved state before restarting."
instance Exception FailedShutdown

runUntilStopped :: IO () -> IO () -> IO ()
runUntilStopped action flush = mask $ \restore -> do
    result <- try (restore action)
    case result of
        Right () -> flush
        Left cause | Just StopRequested <- fromException cause -> flush
        Left cause -> do
            saved <- try flush
            case saved of
                Right () -> throwIO cause
                Left failure -> throwIO (FailedShutdown cause failure)
