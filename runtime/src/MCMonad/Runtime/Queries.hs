-- | An action can roll back its callback table after its request has
-- reached the socket. Its ticket must stay spent until the socket closes.
module MCMonad.Runtime.Queries (Queries, Mode(..), Refusal(..), new, register, finish) where

import Data.IORef (IORef, atomicModifyIORef', newIORef)
import qualified Data.Map.Strict as Map
import Data.Word (Word64)

data Queries a = Queries !(IORef Word64) !(Map.Map Word64 (Mode, a))

-- Only an activation can outpace its AX focus. A direct user action
-- (especially Close) must never be redirected by a later read.
data Mode = Once | RetryEmptyAt !Integer deriving Eq
data Refusal = Full | Exhausted deriving Eq

instance Show Refusal where
    show Full = "All 256 focus requests are pending. No query was sent. Retry once the daemon replies."
    show Exhausted = "The session has used every focus request ID. No query was sent. Restart McMonad."

new :: IO (Queries a)
new = Queries <$> newIORef 0 <*> pure Map.empty

register :: Mode -> a -> Queries a -> IO (Either Refusal (Word64, Queries a))
register mode action (Queries counter pending)
    | Map.size pending >= 256 = pure (Left Full)
    | otherwise = do
        ticket <- atomicModifyIORef' counter $ \lastIssued ->
            if lastIssued == maxBound then (lastIssued, Left Exhausted)
            else let next = lastIssued + 1 in (next, Right next)
        pure $ fmap (\n -> (n, Queries counter (Map.insert n (mode, action) pending))) ticket

finish :: Word64 -> Queries a -> (Maybe (Mode, a), Queries a)
finish ticket (Queries counter pending) =
    let (action, rest) = Map.updateLookupWithKey (\_ _ -> Nothing) ticket pending
    in (action, Queries counter rest)
