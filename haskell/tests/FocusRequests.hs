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
import MCMonad (Full(..), Layout(..), MConfig(..), defaultConfig, io, kill, queryFocusedWindow)
import Replay

main :: IO ()
main = replayWith config "focus requests" replay
  where
    failure = io (fail "Synthetic hook failure")
    config = defaultConfig
        { layoutHook = Layout Full
        , mcKeys = const $ Map.fromList
            [ ((0,0), queryFocusedWindow (const (pure ())) >> failure)
            , ((0,1), kill)
            , ((0,2), queryFocusedWindow (const failure))
            ]
        }

data Effect = Query Word64 | Close Int Int | Barrier | Other deriving (Eq, Show)

instance FromJSON Effect where
    parseJSON = withObject "command" $ \o -> (o .: "cmd" :: Parser Text) >>= \case
        "query-focused-window" -> Query <$> o .: "id"
        "close-window" -> Close <$> o .: "windowId" <*> o .: "pid"
        "set-debug-overlays" -> pure Barrier
        _ -> pure Other

replay :: Brain -> IO ()
replay brain = do
    void $ startEmpty brain
    let press key = do
            event brain "hotkey-pressed" ["hotkeyId" .= (key :: Int)]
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
    putStrLn "Focus queries survive aborted hooks, callback failures and delayed replies."
