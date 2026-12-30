{-# LANGUAGE OverloadedStrings #-}

-- | The v1 wire vocabulary carried between the daemon, brain and client.
-- The daemon supplies ancestry. Callers cannot choose a source for notices.
module MCMonad.Wire.Control
    ( Request(..), parseRequest, requestArgs
    , Workspace(..), Snapshot(..), Reply(..), Failure(..), explain
    ) where

import Data.Aeson
import Data.Int (Int32)
import Data.Word (Word32)
import GHC.Generics (Generic)
import Text.Read (readMaybe)

import MCMonad.Core (WindowRef(..))

data Request = Status | View String | Shift WindowRef String String deriving (Eq, Show)

-- | Strings keep the command line and the wire identical. Decimal ids
-- must be canonical, positive and in range before conversion.
parseRequest :: [String] -> Either Failure Request
parseRequest ("v1":args) = case args of
    ["status"] -> Right Status
    ["view", to] -> Right (View to)
    ["shift", wid, pid, from, to]
        | Just w <- decimal (maxBound :: Word32) wid
        , Just p <- decimal (maxBound :: Int32) pid ->
            Right (Shift (WindowRef w p) from to)
    _ -> Left InvalidRequest
  where
    decimal :: Integral a => a -> String -> Maybe a
    decimal upper s
        | length s <= 10, Just n <- readMaybe s
        , n > 0, n <= toInteger upper, show n == s = Just (fromInteger n)
        | otherwise = Nothing
parseRequest _ = Left UnsupportedVersion

requestArgs :: Request -> [String]
requestArgs request = "v1" : case request of
    Status -> ["status"]
    View to -> ["view", to]
    Shift (WindowRef w p) from to -> ["shift", show w, show p, from, to]

-- No titles, app names, paths, OCR, browser data, or window geometry.
data Workspace = Workspace { tag :: String, screen :: Maybe Int, windows :: [WindowRef] }
    deriving (Eq, Show, Generic)
data Snapshot = Snapshot { current :: String, focused :: Maybe WindowRef, workspaces :: [Workspace] }
    deriving (Eq, Show, Generic)
instance ToJSON Workspace
instance FromJSON Workspace
instance ToJSON Snapshot
instance FromJSON Snapshot

data Failure = InvalidRequest | UnsupportedVersion | Disabled | Expired | Busy | UnverifiedPeer
             | UnknownWorkspace | StaleWindow | StickyWindow | Unconfirmed
    deriving (Eq, Show, Generic)
instance ToJSON Failure
instance FromJSON Failure

explain :: Failure -> String
explain InvalidRequest = "Invalid workspace request. Nothing changed. Check the command and its arguments."
explain UnsupportedVersion = "Unsupported control protocol. Nothing changed. Use the v1 client."
explain Disabled = "Workspace control is off. Nothing changed. Enable services.mcmonad.workspaceControl and restart McMonad."
explain Expired = "The request expired before execution. Nothing changed. Check status and try again."
explain Busy = "Workspace control is busy. Nothing changed. Try again after other requests finish."
explain UnverifiedPeer = "Could not identify the local sender. Nothing changed. Connect directly from the logged-in user."
explain UnknownWorkspace = "No such destination workspace. Nothing changed. Check the tags in status."
explain StaleWindow = "The selected window is no longer on the expected workspace. Nothing changed. Refresh status."
explain StickyWindow = "Sticky windows follow their display. Nothing changed. Unstick the window first."
explain Unconfirmed = "McMonad could not confirm the requested change. Check status before trying again."

data Reply = Confirmed Snapshot | Failed Failure deriving (Eq, Show)

instance ToJSON Reply where
    toJSON reply = object $ ("version" .= (1 :: Int)) : case reply of
        Confirmed s -> ["ok" .= True, "state" .= s]
        Failed e -> ["ok" .= False, "error" .= e, "message" .= explain e]

instance FromJSON Reply where
    parseJSON = withObject "workspace reply" $ \o -> do
        version <- o .: "version"
        if version /= (1 :: Int) then fail "Unsupported workspace reply version."
        else do
            ok <- o .: "ok"
            if ok then Confirmed <$> o .: "state" else Failed <$> o .: "error"
