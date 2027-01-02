{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- A user action can send a query before throwing. Restoring its old
-- Haskell state cannot recall a request already written to the socket.
module Main where

import Control.Monad (unless, void)
import Data.Aeson
import Data.Aeson.Types (Parser)
import qualified Data.Map as Map
import Data.Text (Text)
import Data.Word (Word64)
import MCMonad
    ( Full(..), Layout(..), MConfig(..), WindowRef(..), defaultConfig, focusWindowAnywhere
    , io, jumpToActiveWindow, kill, queryFocusedWindow, viewWorkspace, xmonadClassic )
import Replay

main :: IO ()
main = replayCases ("focus requests", config, replay)
    [("classic focus requests", xmonadClassic config, replay)]
  where
    failure = io (fail "Synthetic hook failure")
    config = defaultConfig
        { layoutHook = Layout Full
        , mcKeys = const $ Map.fromList
            [ ((0,0), queryFocusedWindow (const (pure ())) >> failure)
            , ((0,1), kill)
            , ((0,2), queryFocusedWindow (const failure))
            , ((0,3), jumpToActiveWindow)
            , ((0,4), viewWorkspace "removed")
            , ((0,5), focusWindowAnywhere (WindowRef 11 999))
            ]
        }

data Effect = Query Word64 | Close Int Int | Barrier | Other Text deriving (Eq, Show)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> (o .: "cmd" :: Parser Text) >>= \case
        "query-focused-window" -> Query <$> o .: "id"
        "close-window" -> Close <$> o .: "windowId" <*> o .: "pid"
        "set-debug-overlays" -> pure Barrier
        cmd -> pure (Other cmd)

replay :: Brain -> IO ()
replay brain = do
    void $ startEmpty brain
    let hotkey key = event brain "hotkey-pressed" ["hotkeyId" .= (key :: Int)]
        press key = do
            hotkey key
            batch <- through brain (\case Query _ -> True; _ -> False)
            case [n | Query n <- batch] of
                [n] -> pure n
                _ -> fail "A single binding must send exactly one focus query"
        reply ident wid = event brain "focused-window-query-response"
            ["id" .= ident, "windowId" .= (wid :: Int), "pid" .= (101 :: Int)]
        expect label wanted = do
            event brain "menu-toggle-debug" []
            batch <- through brain (== Barrier)
            let actual = filter (/= Barrier) batch
            unless (actual == wanted) $
                fail (label ++ " expected " ++ show wanted ++ ", observed " ++ show actual)

    aborted <- press 0
    valid <- press 1
    -- Clicking cancels automatic focus checks, never a requested close.
    event brain "user-mouse-down" []
    reply aborted 11
    reply valid 12
    expect "A failed hotkey must not redirect the next close" [Close 12 101]

    broken <- press 2
    next <- press 1
    reply broken 11
    reply next 12
    expect "A failed callback must not consume the following answer" [Close 12 101]

    -- Full has parked 11. Until the close is confirmed it cannot be
    -- activated as 12's successor.
    let create wid = event brain "window-created"
            ["windowId" .= (wid :: Int), "pid" .= (101 :: Int), "frame" .= screenFrame]
    create 11
    create 12
    first <- press 1
    second <- press 1
    event brain "focused-window-query-empty" ["id" .= second]
    reply second 11
    reply first 12
    reply first 11
    expect "Empty and repeated replies cannot transfer between requests" [Close 12 101]

    -- Both windows still belong to 101. A stale selection must not even
    -- republish the layout, which would invalidate a guarded desktop revision.
    press 3 >>= \ticket -> reply ticket 99
    expect "A Dock activation for an unmanaged window" []
    hotkey 5
    expect "A configured binding for an earlier window owner" []
    hotkey 4
    expect "A configured binding for a removed workspace" []
    putStrLn "Focus queries survive aborted hooks, callback failures and delayed replies."
