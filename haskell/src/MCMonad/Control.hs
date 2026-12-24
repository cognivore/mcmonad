{-# LANGUAGE OverloadedStrings #-}

-- | The workspace API. Request and reply codecs are shared by the client
-- and the brain. The daemon authenticates the socket, supplies ancestry
-- and carries the result back without ever choosing a workspace.
module MCMonad.Control
    ( Request, parseRequest, requestArgs
    , Change(..), plan, destination, observed
    , Reply(..), Failure(..), explain, snapshot, confirms
    ) where

import Data.Aeson
import Data.Int (Int32)
import qualified Data.Set as Set
import Data.Word (Word32)
import GHC.Generics (Generic)
import Text.Read (readMaybe)
import qualified XMonad.StackSet as W

import MCMonad.Core (ScreenId(..), WindowRef(..))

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

data Change = Select String | Move WindowRef String deriving (Eq, Show)

destination :: Change -> String
destination (Select to) = to
destination (Move _ to) = to

-- | Called on the event-loop thread, just before applying the change.
-- Refuse a stale selection even if a different window now has focus.
plan :: Request -> Set.Set WindowRef -> W.StackSet String l WindowRef s d
     -> Either Failure (Maybe Change)
plan Status _ _ = Right Nothing
plan (View to) _ ws
    | not (W.tagMember to ws) = Left UnknownWorkspace
    | W.currentTag ws == to = Right Nothing
    | otherwise = Right (Just (Select to))
plan (Shift w from to) sticky ws
    | not (W.tagMember to ws) = Left UnknownWorkspace
    | W.findTag w ws /= Just from = Left StaleWindow
    | from == to = Right Nothing
    | Set.member w sticky = Left StickyWindow
    | otherwise = Right (Just (Move w to))

observed :: Change -> W.StackSet String l WindowRef s d -> Bool
observed (Select to) ws = W.currentTag ws == to
observed (Move w to) ws = W.findTag w ws == Just to

-- No titles, app names, paths, OCR, browser data, or window geometry.
data Workspace = Workspace { tag :: String, screen :: Maybe Int, windows :: [WindowRef] }
    deriving (Eq, Show, Generic)
data Snapshot = Snapshot { current :: String, focused :: Maybe WindowRef, workspaces :: [Workspace] }
    deriving (Eq, Show, Generic)
instance ToJSON Workspace
instance FromJSON Workspace
instance ToJSON Snapshot
instance FromJSON Snapshot

snapshot :: W.StackSet String l WindowRef ScreenId d -> Snapshot
snapshot ws = Snapshot (W.currentTag ws) (W.peek ws) $
    [ describe (Just n) (W.workspace s) | s <- W.screens ws, let S n = W.screen s ]
    ++ map (describe Nothing) (W.hidden ws)
  where
    describe sid w = Workspace (W.tag w) sid (W.integrate' (W.stack w))

-- | A successful reply must describe the requested outcome. An omitted or
-- mismatched receipt leaves the caller unable to claim success.
confirms :: Request -> Snapshot -> Bool
confirms request result =
    case request of
        Status -> [() | w <- workspaces result, tag w == current result] == [()]
        View to -> current result == to
        Shift w _ to -> [tag space | space <- workspaces result, w `elem` windows space] == [to]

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
