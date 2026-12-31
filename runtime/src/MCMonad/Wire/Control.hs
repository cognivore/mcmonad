{-# LANGUAGE OverloadedStrings #-}

-- | The v1 wire vocabulary carried between the daemon, brain and client.
-- The daemon supplies ancestry. Callers cannot choose a source for notices.
module MCMonad.Wire.Control
    ( Request(..), parseRequest, requestArgs, Revision, revisionFor
    , Workspace(..), Snapshot(..), Reply(..), Failure(..), explain
    ) where

import Data.Aeson
import Data.Int (Int32)
import Data.Text (Text)
import qualified Data.UUID.Types as UUID
import Data.Word (Word32)
import GHC.Generics (Generic)
import Text.Read (readMaybe)

import MCMonad.Core (WindowRef(..))

-- The daemon supplies a fresh UUID for each request. A well-formed UUID
-- alone never authorises a command. Only the event loop knows the live one.
type Revision = UUID.UUID

revisionFor :: Text -> Maybe Revision
revisionFor = UUID.fromText

data Request = Status | GuardedStatus
             | View String (Maybe Revision)
             | Shift WindowRef String String (Maybe Revision)
    deriving (Eq, Show)

-- | Strings keep the command line and the wire identical. Decimal ids
-- must be canonical, positive and in range before conversion.
parseRequest :: [String] -> Either Failure Request
parseRequest ("v1":args) = case args of
    ["status"] -> Right Status
    ["status", "--guarded"] -> Right GuardedStatus
    "view":to:rest -> View to <$> condition rest
    "shift":wid:pid:from:to:rest
        | Just w <- decimal (maxBound :: Word32) wid
        , Just p <- decimal (maxBound :: Int32) pid ->
            Shift (WindowRef w p) from to <$> condition rest
    _ -> Left InvalidRequest
  where
    condition [] = Right Nothing
    condition ["--if-current", token]
        | length token == 36, Just r <- UUID.fromString token = Right (Just r)
    condition _ = Left InvalidRequest

    decimal :: Integral a => a -> String -> Maybe a
    decimal upper s
        | length s <= 10, Just n <- readMaybe s
        , n > 0, n <= toInteger upper, show n == s = Just (fromInteger n)
        | otherwise = Nothing
parseRequest _ = Left UnsupportedVersion

requestArgs :: Request -> [String]
requestArgs request = "v1" : case request of
    Status -> ["status"]
    GuardedStatus -> ["status", "--guarded"]
    View to guard -> ["view", to] ++ condition guard
    Shift (WindowRef w p) from to guard -> ["shift", show w, show p, from, to] ++ condition guard
  where
    condition = maybe [] (\r -> ["--if-current", UUID.toString r])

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
             | UnknownWorkspace | StaleWindow | StaleRevision | StickyWindow | Unconfirmed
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
explain StaleRevision = "This desktop revision is no longer current. Nothing changed. Read guarded status again and check for intervening moves."
explain StickyWindow = "Sticky windows follow their display. Nothing changed. Unstick the window first."
explain Unconfirmed = "McMonad could not confirm the requested change. Check status before trying again."

data Reply = Confirmed Snapshot | Guarded Revision Snapshot | Failed Failure deriving (Eq, Show)

instance ToJSON Reply where
    toJSON reply = object $ ("version" .= (1 :: Int)) : case reply of
        Confirmed s -> ["ok" .= True, "state" .= s]
        Guarded r s -> ["ok" .= True, "state" .= s, "revision" .= r]
        Failed e -> ["ok" .= False, "error" .= e, "message" .= explain e]

instance FromJSON Reply where
    parseJSON = withObject "workspace reply" $ \o -> do
        version <- o .: "version"
        if version /= (1 :: Int) then fail "Unsupported workspace reply version."
        else do
            ok <- o .: "ok"
            if ok then do
                revision <- o .:? "revision"
                maybe Confirmed Guarded revision <$> o .: "state"
            else Failed <$> o .: "error"
