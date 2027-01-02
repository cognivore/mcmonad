{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Main where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, void)
import Data.Aeson
import Data.Text (Text)
import Data.Word (Word64)

import MCMonad (WindowRef(..))
import Replay

main :: IO ()
main = replayMain "focus/close" replay

data Effect = Query Word64 | Focus WindowRef | Hide [WindowRef]
            | Reveal (Maybe Int) | Workspace Text | Cmd Text
            deriving (Show, Eq)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> o .: "cmd" >>= \case
        "query-focused-window" -> Query <$> o .: "id"
        "focus-window" -> Focus <$> (WindowRef <$> o .: "windowId" <*> o .: "pid")
        "hide-windows" -> Hide <$> o .: "windows"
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
            unless (all (\case Hide _ -> True; _ -> False) effects) $
                fail ("An unsolicited focus change produced " ++ show effects)
    void $ startEmpty brain
    create 11 101 >> wait overlay
    -- Nothing is there to focus, but the user asked to see it.
    ev "menu-view-workspace" ["tag" .= ("r1"::Text)]
    wait (Workspace "r1") >> wait overlay >> wait (Reveal Nothing)
    create 12 101 >> wait overlay
    create 13 102 >> wait (Focus (WindowRef 13 102)) >> wait overlay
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
    unless (Focus (WindowRef 12 101) `elem` effects && Workspace "r1" `elem` effects &&
            Focus (WindowRef 11 101) `notElem` effects && Workspace "1" `notElem` effects) $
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
    wait (Focus (WindowRef 11 101)) >> wait (Workspace "1") >> wait overlay
    ev "menu-view-workspace" ["tag" .= ("r1"::Text)]
    wait (Focus (WindowRef 12 101)) >> wait (Workspace "r1") >> wait overlay >> wait (Reveal (Just 12))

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
    wait (Focus (WindowRef 11 101)) >> wait (Workspace "1") >> wait overlay
    putStrLn "Focus replay passed: local survivor, empty workspace, and deliberate activation."

    -- One other screen, one hidden workspace. Only the hidden one needs
    -- re-parking. Neither may steal focus without native confirmation.
    let secondary = object
            [ "screenId" .= (1 :: Int), "role" .= ("secondary" :: Text)
            , "frame" .= object ["x" .= (1200 :: Int), "y" .= (0 :: Int),
                                 "w" .= (1200 :: Int), "h" .= (800 :: Int)] ]
        view tag wid = do
            ev "menu-view-workspace" ["tag" .= (tag :: Text)]
            wait overlay >> wait (Reveal wid)
        point name (WindowRef w p) = ev name ["windowId" .= w, "pid" .= p]
        click target = ev "user-mouse-down" [] >> point "focused-window-changed" target
        confirm expected target@(WindowRef w p) tag = do
            batch <- through brain (\case Query _ -> True; _ -> False)
            case reverse batch of
                Query n : prior | reverse prior == expected ->
                    ev "focused-window-query-response" ["id" .= n, "windowId" .= w, "pid" .= p]
                _ -> fail ("Expected " ++ show expected ++ " then one confirmation, saw " ++ show batch)
            moves <- before overlay
            unless (elem (Focus target) moves && elem (Workspace tag) moves) $
                fail ("Unexpected focus after confirmation: " ++ show moves)
            pure (concat [ws | Hide ws <- moves])
        other = WindowRef 20 200
        hidden = WindowRef 30 300
        sibling = WindowRef 10 100
        replacement = WindowRef 11 109
    ev "screens-changed" ["screens" .= [screenInfo, secondary]]
    wait overlay
    view "o" Nothing >> create 20 200 >> wait overlay
    view "r1" Nothing >> create 30 300 >> wait overlay
    view "1" (Just 11) >> create 10 100 >> wait overlay
    destroy 11 >> wait overlay
    create 11 109 >> wait (Focus replacement) >> wait overlay

    -- An unmanaged owner's event must leave the new owner's intent armed.
    focusEvent "focused-window-changed"
    ev "front-app-changed" ["pid" .= (109 :: Int)]
    quiet
    -- Some applications activate before their AX focus is available.
    -- Neither a superseded request nor its duplicate can start a retry.
    let activate = do
            ev "user-mouse-down" []
            ev "front-app-changed" ["pid" .= (100 :: Int)]
            query
        empty n = ev "focused-window-query-empty" ["id" .= n]
        retry = do
            initial <- activate
            empty initial
            ev "menu-toggle-debug" []
            issued <- before (Cmd "set-debug-overlays")
            empty initial
            case issued of
                [Query again] | again > initial -> pure again
                _ -> fail ("Expected one fresh activation query, saw " ++ show issued)
        settle n = ev "focused-window-query-response"
            ["id" .= n, "windowId" .= (10 :: Int), "pid" .= (100 :: Int)]
    late <- activate
    ev "user-mouse-down" [] >> empty late >> quiet
    retry >>= empty
    quiet
    displaced <- retry
    ev "user-mouse-down" [] >> settle displaced >> quiet
    retry >>= settle
    wait (Focus sibling) >> wait overlay
    quiet
    click replacement
    wait (Focus replacement) >> wait overlay
    putStrLn "An activation retries one empty read while its focus is current."

    click sibling
    moves <- before overlay
    unless (elem (Focus sibling) moves && null [() | Query _ <- moves]) $
        fail ("Expected immediate local focus, saw " ++ show moves)
    click other
    parked <- confirm [] other "o"
    unless (null parked) $ fail ("Switching screens parked " ++ show parked)
    click hidden
    offscreen <- confirm [Hide [hidden]] hidden "r1"
    unless (elem sibling offscreen && elem replacement offscreen && notElem other offscreen) $
        fail ("Expected only the displaced primary workspace to be parked, saw " ++ show offscreen)
    -- The confirmation can match its request even after the hidden
    -- window closes. The current workspace and focus have not changed.
    click sibling
    pending <- query
    destroy 10 >> wait overlay
    settle pending >> quiet
    putStrLn "Focus replay passed across displays, hidden workspaces and recycled window IDs."
