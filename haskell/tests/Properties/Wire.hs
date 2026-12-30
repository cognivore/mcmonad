{-# LANGUAGE OverloadedStrings #-}
module Properties.Wire (properties) where

import qualified Data.Aeson as Aeson
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Int (Int32)
import qualified Data.List as L
import qualified Data.Text as Text
import Data.Word (Word32, Word64)
import MCMonad.Core (ScreenDetail(..), Rectangle(..))
import MCMonad.IPC
    ( WindowInfo(..), Command(..), Event(..), eventLogSummary, decodeEvent
    , OverlayScreenEntry(..), OverlayIgnoredWindow(..), parseIgnoredFact )
import Properties.Fixtures
import Test.QuickCheck

-- The OCR-index switch is the one config bit the daemon acts on without
-- ever answering; the wire name is the whole contract.
prop_ocr_index_wire :: Bool -> Property
prop_ocr_index_wire on =
    let json = BL.unpack (Aeson.encode (SetOcrIndex on))
    in conjoin
        [ counterexample json (property ("\"cmd\":\"set-ocr-index\"" `L.isInfixOf` json))
        , counterexample json (property (("\"on\":" ++ (if on then "true" else "false")) `L.isInfixOf` json))
        ]

-- The overlay screen entry carries its isActive flag on the wire
prop_overlayScreen_wire_is_active :: Bool -> Property
prop_overlayScreen_wire_is_active active =
    let json = BL.unpack (Aeson.encode (OverlayScreenEntry 0 (Rectangle 0 0 1 1) "1" active []))
    in counterexample json (property (("\"isActive\":" ++ (if active then "true" else "false")) `L.isInfixOf` json))

prop_focus_query :: Positive Word64 -> Bool
prop_focus_query (Positive ticket) =
    let wire name fields = Aeson.encode $ Aeson.object
            (["event" Aeson..= (name :: Text.Text), "id" Aeson..= ticket] ++ fields)
        empty = wire "focused-window-query-empty" []
        answer = wire "focused-window-query-response" ["windowId" Aeson..= (11 :: Int), "pid" Aeson..= (42 :: Int)]
        ask = Aeson.toJSON (QueryFocusedWindow ticket)
    in ask == Aeson.object ["cmd" Aeson..= ("query-focused-window" :: Text.Text), "id" Aeson..= ticket]
       && case (Aeson.decode empty, Aeson.decode answer) of
            (Just (FocusedWindowQueryEmpty a), Just (FocusedWindowQueryResponse b 11 42)) ->
                a == ticket && b == ticket
            _ -> False

prop_invalid_focus_reply :: Bool
prop_invalid_focus_reply = all rejected
    [ "{\"event\":\"focused-window-query-empty\"}"
    , "{\"event\":\"focused-window-query-empty\",\"id\":0}"
    , "{\"event\":\"focused-window-query-empty\",\"id\":18446744073709551616}"
    , "{\"event\":\"focused-window-query-response\",\"id\":1,\"windowId\":0,\"pid\":42}"
    , "{\"event\":\"focused-window-query-response\",\"id\":1,\"windowId\":11,\"pid\":-1}"
    , "{\"event\":\"focused-window-query-response\",\"windowId\":11,\"pid\":42}"
    ]
  where
    rejected message = case decodeEvent message of
        Left _ -> True
        Right _ -> False

prop_title_changed_wire :: Bool
prop_title_changed_wire =
    case Aeson.eitherDecode (BL.pack "{\"event\":\"window-title-changed\",\"windowId\":7,\"pid\":42,\"title\":\"HMRC tax filing system in Rust\"}") of
        Right (WindowTitleChanged 7 42 (Just title)) -> title == Text.pack "HMRC tax filing system in Rust"
        _ -> False

prop_event_logs_redact_content :: String -> Bool
prop_event_logs_redact_content content =
    let secret = "private-window-content-" ++ content
        info = (mkWindowInfo 7 11) { wiTitle = Just (Text.pack secret), wiAppName = Just (Text.pack secret) }
        events = [ WindowCreated info, QueryWindowsResponse [info]
                 , MenuViewWorkspace secret, TimerStart 60 secret
                 , TimerSnooze 60 secret secret, TimerDismiss secret secret
                 , TimerJump secret secret, IgnoredEvent (Text.pack secret) ]
        logs = unlines (map eventLogSummary events)
    in not (secret `L.isInfixOf` logs)
       && "WindowCreated (7,11)" `L.isInfixOf` logs

prop_decode_error_redacts_content :: String -> Bool
prop_decode_error_redacts_content content =
    let secret = "private-window-content-" ++ content
        wire = BL.toStrict $ Aeson.encode $ Aeson.object
            [ "event" Aeson..= ("window-created" :: String)
            , "windowId" Aeson..= secret, "title" Aeson..= secret ]
    in case decodeEvent wire of
         Left message -> not (secret `L.isInfixOf` message)
                         && "withheld for privacy" `L.isInfixOf` message
         Right _ -> False

-- An ignored window's identity is on the wire for the per-screen query
prop_overlayIgnored_wire :: Word32 -> Int32 -> Property
prop_overlayIgnored_wire wid pid =
    let json = BL.unpack (Aeson.encode (OverlayIgnoredWindow wid pid))
    in counterexample json $ property $
        ("\"windowId\":" ++ show wid) `L.isInfixOf` json && ("\"pid\":" ++ show pid) `L.isInfixOf` json

-- The ignored-window fact survives its JSON form
prop_ignoredFact_parses_back :: ScreenDetail -> Word32 -> Int32 -> Bool
prop_ignoredFact_parses_back (SD r) wid pid =
    let json = "{\"windowId\":" ++ show wid ++ ",\"pid\":" ++ show pid
            ++ ",\"frame\":" ++ BL.unpack (Aeson.encode r) ++ "}"
    in (Aeson.decode (BL.pack json) >>= parseMaybe parseIgnoredFact) == Just (wid, pid, r)

-- The reply names the attributed ids under the echoed frame
prop_ignoredAttributionReply_wire :: ScreenDetail -> [Word32] -> Property
prop_ignoredAttributionReply_wire (SD r) wids =
    let json = BL.unpack (Aeson.encode (IgnoredAttributionReply r wids))
    in counterexample json $ property $
        "\"cmd\":\"ignored-attribution-reply\"" `L.isInfixOf` json
        && ("\"windowIds\":[" ++ L.intercalate "," (map show wids) ++ "]") `L.isInfixOf` json

properties :: [(String, Property)]
properties =
    [ ("ocr-index wire format", property prop_ocr_index_wire)
    , ("overlay screen wire carries isActive", property prop_overlayScreen_wire_is_active)
    , ("focus request and both answers retain their ID", property prop_focus_query)
    , ("invalid focus replies cannot select a window", property prop_invalid_focus_reply)
    , ("title-changed wire format", property prop_title_changed_wire)
    , ("event logs redact window and peer content", property prop_event_logs_redact_content)
    , ("decode errors redact payload and parser content", property prop_decode_error_redacts_content)
    , ("overlay ignored window wire carries identity", property prop_overlayIgnored_wire)
    , ("ignored: fact JSON parses back", forAll genScreenDetail prop_ignoredFact_parses_back)
    , ("ignored: attribution reply wire format",
       forAll genScreenDetail prop_ignoredAttributionReply_wire)
    ]
