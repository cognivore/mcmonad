-- | Plan workspace control against the actual StackSet and check receipts.
module MCMonad.Control
    ( Request, parseRequest, requestArgs
    , Change(..), plan, destination, observed
    , Reply(..), Failure(..), explain, snapshot, confirms
    ) where

import qualified Data.Set as Set
import qualified XMonad.StackSet as W

import MCMonad.Core (ScreenId(..), WindowRef(..))
import MCMonad.Wire.Control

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
