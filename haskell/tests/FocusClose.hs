{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Main where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, void)
import Data.Aeson
import Data.Text (Text)
import Data.Word (Word64)

import Replay

main :: IO ()
main = replayMain "focus/close" replay

data Effect = Query Word64 | Focus Int | Reveal (Maybe Int) | Workspace Text | Cmd Text deriving (Show, Eq)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> o .: "cmd" >>= \case
        "query-focused-window" -> Query <$> o .: "id"
        "focus-window" -> Focus <$> o .: "windowId"
        "reveal" -> Reveal <$> o .:? "windowId"
        "set-workspace-indicator" -> Workspace <$> o .: "tag"
        cmd -> pure (Cmd cmd)

replay :: Brain -> IO ()
replay brain = do
    let before wanted = init <$> through brain (== wanted)
        wait = void . before
        ev = event brain
        create w p = ev "window-created" ["windowId" .= (w::Int), "pid" .= (p::Int),
                                          "frame" .= screenFrame, "appName" .= ("Ghostty"::Text)]
        destroy w = ev "window-destroyed" ["windowId" .= (w::Int)]
        focusEvent name = ev name ["windowId" .= (11::Int), "pid" .= (101::Int)]
        query = do
            replies <- through brain (\case Query _ -> True; _ -> False)
            case [n | Query n <- replies] of
                [n] -> pure n
                _ -> fail "Expected one focus request"
        reply n = ev "focused-window-query-response"
            ["id" .= n, "windowId" .= (11::Int), "pid" .= (101::Int)]
        answer = query >>= reply
        overlay = Cmd "set-overlay-state"
        quiet = do
            ev "menu-toggle-debug" []
            effects <- before (Cmd "set-debug-overlays")
            unless (all (\case Cmd "hide-windows" -> True; _ -> False) effects) $
                fail ("An unsolicited focus change produced " ++ show effects)
    void $ startEmpty brain
    create 11 101 >> wait overlay
    -- Nothing is there to focus, but the user asked to see it.
    ev "menu-view-workspace" ["tag" .= ("r1"::Text)]
    wait (Workspace "r1") >> wait overlay >> wait (Reveal Nothing)
    create 12 101 >> wait overlay
    create 13 102 >> wait (Focus 13) >> wait overlay
    threadDelay 750000

    -- macOS has already handed focus to 11, on workspace 1. Window 12
    -- shares its PID and survives the close on r1.
    ev "front-app-changed" ["pid" .= (101::Int)]
    answer
    threadDelay 80000
    destroy 13
    effects <- before overlay
    -- The user closed nothing here, so no Space is left for it.
    unless (null [() | Reveal _ <- effects]) $
        fail ("A window that closed by itself revealed another: " ++ show effects)
    unless (Focus 12 `elem` effects && Workspace "r1" `elem` effects &&
            Focus 11 `notElem` effects && Workspace "1" `notElem` effects) $
        fail ("Closing 13 should focus survivor 12 on r1. Observed " ++ show effects)
    threadDelay 300000
    quiet

    -- A click on the current survivor and a round trip between workspaces
    -- both leave the original tag and stack focus when the reply arrives.
    let holdAcross :: IO () -> IO ()
        holdAcross newer = do
            ev "user-mouse-down" []
            focusEvent "focused-window-changed"
            stale <- query
            newer
            reply stale
            quiet
    holdAcross (ev "user-mouse-down" [])
    -- Two native reads can race even without a click. A newer answer
    -- confirming the existing focus changes neither the stack nor its tag.
    holdAcross $ do
        ev "front-app-changed" ["pid" .= (101::Int)]
        fresh <- query
        ev "focused-window-query-response"
            ["id" .= fresh, "windowId" .= (12::Int), "pid" .= (101::Int)]
    holdAcross $ do
        ev "front-app-changed" ["pid" .= (101::Int)]
        query >>= \n -> ev "focused-window-query-empty" ["id" .= n]
    holdAcross $ ev "focused-window-changed"
        ["windowId" .= (12::Int), "pid" .= (101::Int)]
    holdAcross $ do
        ev "menu-view-workspace" ["tag" .= ("1"::Text)]
        wait (Reveal (Just 11))
        ev "menu-view-workspace" ["tag" .= ("r1"::Text)]
        wait (Reveal (Just 12))

    -- With the same two surviving windows, a deliberate app switch should
    -- still reach 11, even though 12 belongs to the same process on r1.
    ev "user-mouse-down" []
    ev "front-app-changed" ["pid" .= (101::Int)]
    answer
    answer
    wait (Focus 11) >> wait (Workspace "1") >> wait overlay
    ev "menu-view-workspace" ["tag" .= ("r1"::Text)]
    wait (Focus 12) >> wait (Workspace "r1") >> wait overlay >> wait (Reveal (Just 12))

    destroy 12
    wait (Workspace "r1") >> wait overlay
    threadDelay 750000
    focusEvent "focused-window-changed"
    threadDelay 300000
    quiet

    -- A physical click releases the empty-workspace guard. The first
    -- confirmation is empty, then a fresh activation succeeds.
    ev "user-mouse-down" []
    focusEvent "focused-window-changed"
    query >>= \n -> ev "focused-window-query-empty" ["id" .= n]
    quiet
    ev "front-app-changed" ["pid" .= (101::Int)]
    answer
    answer
    wait (Focus 11) >> wait (Workspace "1") >> wait overlay
    putStrLn "Focus replay passed: local survivor, empty workspace, and deliberate activation."
