{-# LANGUAGE OverloadedStrings #-}

-- | The command consumer is Swift. Compare whole JSON objects against
-- independent wire-22 fixtures, including nulls, omitted keys and the
-- public control reply embedded as a string on the private channel.
module Commands (checkCommands) where

import Control.Monad (unless)
import Data.Aeson (Value, eitherDecode, eitherDecodeStrict', encode, object, toJSON, (.=))
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8, encodeUtf8)

import MCMonad.Core (Rectangle(..), Timer(..), WindowRef(..))
import qualified MCMonad.IPC as C
import qualified MCMonad.Wire.Control as Control

checkCommands :: IO ()
checkCommands = do
    let frame = Rectangle (-9) 4.5 77 22
        ref = WindowRef 17 42
        check cmd json = case eitherDecodeStrict' (encodeUtf8 json) of
            Left problem -> fail ("Invalid command fixture: " ++ problem)
            Right expected -> matches cmd expected
    check (C.SetFrames [C.FrameAssignment 17 42 frame])
        "{\"cmd\":\"set-frames\",\"frames\":[{\"windowId\":17,\"pid\":42,\"frame\":{\"x\":-9,\"y\":4.5,\"w\":77,\"h\":22}}]}"
    check (C.FocusWindow 17 42) "{\"cmd\":\"focus-window\",\"windowId\":17,\"pid\":42}"
    check (C.Reveal Nothing) "{\"cmd\":\"reveal\"}"
    check (C.Reveal (Just (17,42))) "{\"cmd\":\"reveal\",\"windowId\":17,\"pid\":42}"
    check (C.HideWindows [ref]) "{\"cmd\":\"hide-windows\",\"windows\":[{\"windowId\":17,\"pid\":42}]}"
    check (C.ShowWindows []) "{\"cmd\":\"show-windows\",\"windows\":[]}"
    check C.QueryWindows "{\"cmd\":\"query-windows\"}"
    check C.QueryScreens "{\"cmd\":\"query-screens\"}"
    check (C.RegisterHotkeys [C.HotkeySpec 3 35 65536])
        "{\"cmd\":\"register-hotkeys\",\"hotkeys\":[{\"id\":3,\"keyCode\":35,\"modifiers\":65536}]}"
    check (C.CloseWindow 17 42) "{\"cmd\":\"close-window\",\"windowId\":17,\"pid\":42}"
    check (C.SetWorkspaceIndicator "") "{\"cmd\":\"set-workspace-indicator\",\"tag\":\"\"}"
    check (C.WarpMouse (-9) 4.5) "{\"cmd\":\"warp-mouse\",\"x\":-9,\"y\":4.5}"
    check (C.SetDebugOverlays False) "{\"cmd\":\"set-debug-overlays\",\"on\":false}"
    let win = C.OverlayWindowEntry 17 42 Nothing (Just "λ") Nothing (Just "2") frame True False
        screen = C.OverlayScreenEntry 7 frame "2" True [win]
        overlay = C.OverlaySnapshot False [screen] [C.OverlayHiddenWorkspace "1" []]
                      [C.OverlayIgnoredWindow 8 9]
    check (C.SetOverlayState overlay) $
        "{\"cmd\":\"set-overlay-state\",\"snapshot\":{\"debugOverlays\":false,"
        <> "\"screens\":[{\"screenId\":7,\"frame\":{\"x\":-9,\"y\":4.5,\"w\":77,\"h\":22},"
        <> "\"workspaceTag\":\"2\",\"isActive\":true,\"windows\":[{\"windowId\":17,\"pid\":42,"
        <> "\"appName\":null,\"title\":\"λ\",\"bundleId\":null,\"workspaceTag\":\"2\","
        <> "\"frame\":{\"x\":-9,\"y\":4.5,\"w\":77,\"h\":22},\"isFocused\":true,\"isFloating\":false}]}],"
        <> "\"hiddenWorkspaces\":[{\"tag\":\"1\",\"windows\":[]}],\"ignoredWindows\":[{\"windowId\":8,\"pid\":9}]}}"
    check (C.QueryFocusedWindow maxBound) "{\"cmd\":\"query-focused-window\",\"id\":18446744073709551615}"
    check C.ShowWindowPicker "{\"cmd\":\"show-window-picker\"}"
    check (C.ShowSpotlight "later") "{\"cmd\":\"show-spotlight\",\"mode\":\"later\"}"
    check (C.SetOcrIndex True) "{\"cmd\":\"set-ocr-index\",\"on\":true}"
    check (C.SetLinkBrowsers ["a"]) "{\"cmd\":\"set-link-browsers\",\"bundleIds\":[\"a\"]}"
    check (C.OpenLink 9 (C.ShowIn Nothing)) "{\"cmd\":\"open-link\",\"id\":9,\"quiet\":false}"
    let notice = C.LinkNotice Nothing (Just "2")
    check (C.OpenLink 9 (C.QuietlyIn (Just ref) notice)) $
        "{\"cmd\":\"open-link\",\"id\":9,\"quiet\":true,\"from\":null,"
        <> "\"workspace\":\"2\",\"windowId\":17,\"pid\":42}"
    let reply = Control.Failed Control.Expired
    let requestId = "00000000-0000-0000-0000-000000000007"
    matches (C.WorkspaceReply requestId (Just notice) reply) $ object
        ["cmd" .= ("workspace-reply" :: Text), "id" .= requestId,
         "from" .= (Nothing :: Maybe Text), "workspace" .= ("2" :: Text),
         "reply" .= decodeUtf8 (BL.toStrict (encode reply))]
    check (C.IgnoredAttributionReply frame [8]) $
        "{\"cmd\":\"ignored-attribution-reply\",\"screenFrame\":{\"x\":-9,\"y\":4.5,\"w\":77,\"h\":22},"
        <> "\"windowIds\":[8]}"
    check (C.SetTimers [Timer 2 "tea" 50 "3" Nothing]) $
        "{\"cmd\":\"set-timers\",\"timers\":[{\"id\":2,\"label\":\"tea\","
        <> "\"fireAt\":50,\"workspace\":\"3\",\"durationSec\":null}]}"
    check (C.SetTimers [Timer 3 "brief" 51.5 "two" (Just 0.5)]) $
        "{\"cmd\":\"set-timers\",\"timers\":[{\"id\":3,\"label\":\"brief\","
        <> "\"fireAt\":51.5,\"workspace\":\"two\",\"durationSec\":0.5}]}"
  where
    matches :: C.Command -> Value -> IO ()
    matches cmd expected = do
        let bytes = encode cmd
            actual = eitherDecode bytes
            value = toJSON cmd
        unless (actual == Right expected && value == expected) $
            fail ("Wire command changed: expected " ++ show expected
                  ++ ", streamed " ++ show actual ++ ", value " ++ show value)
        -- A command that fit before must still fit in one socket line.
        let sizes = (BL.length bytes, BL.length (encode value))
        unless (uncurry (<=) sizes) $
            fail ("The streamed command exceeded its previous byte budget. "
                  ++ "Observed (streamed, original) " ++ show sizes)
