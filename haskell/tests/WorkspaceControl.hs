{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Monad (unless, void)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.List (mapAccumL)
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import System.Environment (getArgs, setEnv, unsetEnv)
import Test.QuickCheck (Property, classify, elements, forAllShrink, isSuccess,
                        listOf, maxSuccess, quickCheckWithResult, shrinkList, stdArgs, (===))
import qualified XMonad.StackSet as W

import qualified MCMonad.Control as C
import MCMonad.Core (WindowRef(..), ScreenId(..))
import Replay

main :: IO ()
main = do
    args <- getArgs
    if args == ["--test-child"] then replayMain "control" replay else do
        outcome <- quickCheckWithResult stdArgs { maxSuccess = 250 } histories
        unless (isSuccess outcome) $ fail "The workspace command history disagrees with the model."
        unsetEnv "MCMONAD_WORKSPACE_CONTROL"
        replayMain "disabled control" $ \brain -> do
            void (startEmpty brain)
            reject brain ["v1", "view", "o8"] C.Disabled
        setEnv "MCMONAD_WORKSPACE_CONTROL" "1"
        replayMain "control" replay

-- A model with two tags and the home of just one window. Deliberately
-- generate old selectors after a move, with a second window sharing its PID.
histories :: Property
histories = forAllShrink (listOf (elements commands)) (shrinkList (const [])) $ \steps ->
    classify (any (\args -> take 1 args == ["shift"]) steps) "shift" $
    snd (mapAccumL real initial steps) === snd (mapAccumL model ("1", "1") steps)
  where
    commands :: [[String]]
    commands = [["status"], ["view","o8"], ["view","1"], ["view","missing"],
                ["shift","11","101","1","o8"], ["shift","11","101","o8","1"],
                ["shift","11","100","1","o8"], ["shift","11","101","1","1"]]
    target = WindowRef 11 101
    other = WindowRef 12 101
    initial = W.insertUp other (W.insertUp target (W.new () ["1","o8"] [()] :: W.StackSet String () WindowRef ScreenId ()))
    real ws args =
        let decision = C.parseRequest ("v1" : args) >>= \r -> C.plan r Set.empty ws
            after = case decision of
                Right (Just (C.Select to)) -> W.greedyView to ws
                Right (Just (C.Move w to)) -> W.shiftWin to w ws
                _ -> ws
        in (after, (void decision, W.currentTag after, W.findTag target after, W.findTag other after))
    model (shown, location) args =
        let done result current home = ((current,home), (result, current, Just home, Just "1"))
            rejectWith e = done (Left e) shown location
        in case args of
            ["view","missing"] -> rejectWith C.UnknownWorkspace
            ["view",to] -> done (Right ()) to location
            ["shift","11",pid,from,to]
                | pid == "101" && location == from -> done (Right ()) shown to
                | otherwise -> rejectWith C.StaleWindow
            _ -> done (Right ()) shown location

cmd :: Object -> Maybe T.Text
cmd = parseMaybe (.: "cmd")

-- The daemon sends the observed ancestry, never a workspace tag or name.
call :: Brain -> [Int] -> [String] -> Int -> IO (C.Reply, [T.Text], Maybe String, Maybe String)
call brain pids args age = do
    let ident = "12345678-1234-1234-1234-123456789012" :: T.Text
    now <- getPOSIXTime
    event brain "workspace-request"
        ["id" .= ident, "senderPids" .= pids, "args" .= args,
         "issued" .= (realToFrac now - fromIntegral age :: Double)]
    effects <- through brain ((== Just "workspace-reply") . cmd)
    let response = last effects
    unless (parseMaybe (.: "id") response == Just ident) $
        fail "The request and reply IDs differ."
    case parseMaybe (.: "reply") response >>= decodeStrict' . T.encodeUtf8 of
        Nothing -> fail "The CLI could not decode the workspace reply."
        Just result -> pure (result, [name | Just name <- map cmd (init effects)],
                             parseMaybe (.: "from") response, parseMaybe (.: "workspace") response)

reject :: Brain -> [String] -> C.Failure -> IO ()
reject brain args expected = do
    got <- call brain [] args (if expected == C.Expired then 60 else 0)
    unless (got == (C.Failed expected, [], Nothing, Nothing)) $
        fail ("Expected rejection without effects for " ++ show args ++ ", observed " ++ show got)

replay :: Brain -> IO ()
replay brain = do
    void (startEmpty brain)
    let create w = do
            event brain "window-created"
                ["windowId" .= (w::Int), "pid" .= (101::Int), "frame" .= screenFrame,
                 "title" .= ("private-canary"::T.Text)]
            void (through brain ((== Just "set-overlay-state") . cmd))
        accepted pids args notice expected = do
            (reply, effects, origin, dest) <- call brain pids ("v1":args) 0
            case (reply, C.parseRequest ("v1":args)) of
                (C.Confirmed state, Right request)
                    | C.confirms request state, (origin, dest) == notice, expected effects,
                      not ("private-canary" `T.isInfixOf` T.pack (show reply)) -> pure ()
                _ -> fail ("Unexpected control result or notice for " ++ show args
                           ++ ", effects " ++ show effects ++ ", route " ++ show (origin, dest))
        quiet = (Nothing,Nothing)
    accepted [] ["status"] quiet null
    reject brain ["v2","view","o8"] C.UnsupportedVersion
    reject brain ["v1","view","o8"] C.Expired
    reject brain ["v1","view","missing"] C.UnknownWorkspace
    reject brain ["v1","view","o8","claimed-source"] C.InvalidRequest
    create 11
    create 12
    reject brain ["v1","shift","11","o8"] C.InvalidRequest
    reject brain ["v1","shift","4294967307","101","1","o8"] C.InvalidRequest
    reject brain ["v1","shift","11","-1","1","o8"] C.InvalidRequest
    reject brain ["v1","shift","11","102","1","o8"] C.StaleWindow
    reject brain ["v1","shift","11","101","o8","1"] C.StaleWindow
    -- Move the non-focused window. Origin is the first managed ancestor,
    -- captured before the movement, and the active workspace stays put.
    accepted [900,101] ["shift","11","101","1","o8"] (Just "1",Just "o8")
        (\effects -> "hide-windows" `elem` effects && "reveal" `notElem` effects)
    reject brain ["v1","shift","11","101","1","o8"] C.StaleWindow
    accepted [] ["shift","12","101","1","1"] quiet null
    accepted [900] ["view","o8"] (Nothing,Just "o8") (elem "reveal")
    accepted [101] ["view","o8"] quiet null
    accepted [101] ["shift","12","101","1","o8"] quiet (elem "set-overlay-state")
    event brain "window-destroyed" ["windowId" .= (11::Int)]
    void (through brain ((== Just "set-overlay-state") . cmd))
    reject brain ["v1","shift","11","101","o8","1"] C.StaleWindow
    putStrLn "Workspace replay passed with two windows, stale selectors, placement notices and a closed window."
