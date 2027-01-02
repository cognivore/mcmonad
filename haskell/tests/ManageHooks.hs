{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Monad (unless)
import Data.Aeson
import Data.Aeson.Types (Pair, parseMaybe)
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Data.Monoid (Endo(..))
import Data.Text (Text)
import Data.Time.Clock (addUTCTime, getCurrentTime)
import Data.Word (Word32)
import System.Directory (getHomeDirectory)
import System.FilePath ((</>))
import MCMonad
    ( Full(..), Layout(..), MConfig(..), Rectangle(..), WindowRef(..)
    , Departed(..), PendingWindow(..), Query(..), appName, debugOverlays
    , composeOne, composeAll, defaultConfig, doFloat, doFloatNative, doIgnore, doShift
    , gets, idHook, ignoredWindows, io, modify, (<+>)
    , reclaimOrigin, reclaimOriginCap, unmanagedOrigin, windowMetadata )

import Replay

main :: IO ()
main = replayWith config "manage hooks" replay
  where
    config = defaultConfig
        { layoutHook = Layout Full
        , manageHook = hook
        , mcKeys = const (Map.fromList [((0,0), fill), ((0,1), report)])
        }
    hook = composeOne
        [ pure Nothing
        , Just <$> classify
        , error "The first matching hook must stop the search."
        ]
    classify = do
        app <- appName
        case app of
            Just "ignored" -> doIgnore
            Just "native" -> doFloatNative
            Just "routed" -> composeAll [idHook, doFloat] <+> doShift "2" <+> doShift "3"
            _ -> do
                -- A failed transform must also roll back the query that supplied it.
                Query $ modify (\s -> s { debugOverlays = True })
                pure (Endo (\_ -> error "The user transform failed."))

    -- Start both placement histories at capacity before a real close.
    fill = do
        now <- io getCurrentTime
        let at = addUTCTime (-5) now
            place = Departed (PendingWindow "1" [] False Nothing) Nothing
        modify $ \s -> s
            { unmanagedOrigin = Map.fromList [(pid, ("1",at)) | pid <- [100..163]]
            , reclaimOrigin = Map.fromList
                [(WindowRef (fromIntegral i) 100, (place,at)) | i <- [100..99 + reclaimOriginCap]]
            }
    report = do
        exact <- gets reclaimOrigin
        owners <- gets unmanagedOrigin
        ignored <- gets ignoredWindows
        meta <- gets windowMetadata
        home <- io getHomeDirectory
        io $ writeFile (home </> "counts") $ show
            ( Map.size exact, Map.size owners
            , Map.member (WindowRef 4 43) exact, Map.member 43 owners
            , null ignored, Map.member (WindowRef 3 42) meta )

popup :: Rectangle
popup = Rectangle 100 100 350 250

window :: Word32 -> Text -> [Pair]
window n app = ["windowId" .= n, "pid" .= (if n == 4 then 43 else 42 :: Int), "appName" .= app, "frame" .= popup]

replay :: Brain -> IO ()
replay brain = do
    opened <- startWith brain (map object [window 1 "broken", window 2 "native", window 3 "ignored"])
    check "startup" [(1, whole), (2, popup)] opened

    event brain "window-created" (window 4 "broken")
    -- A dropped event still reaches this barrier without a layout pass.
    event brain "menu-toggle-debug" []
    created <- through brain (\o -> parseMaybe (.: "cmd") o == Just ("set-debug-overlays" :: Text))
    check "live creation" [(4, whole)] created

    event brain "hotkey-pressed" ["hotkeyId" .= (0 :: Int)]
    event brain "window-destroyed" ["windowId" .= (4 :: Int)]
    event brain "hotkey-pressed" ["hotkeyId" .= (1 :: Int)]
    event brain "menu-toggle-debug" []
    _ <- through brain (\o -> parseMaybe (.: "cmd") o == Just ("set-debug-overlays" :: Text))
    counts <- readFile (brainHome brain </> "counts")
    unless (counts == show (reclaimOriginCap, 64 :: Int, True, True, False, True)) $
        fail ("A close must keep the latest window and respect both history bounds. Observed " ++ counts)

    event brain "window-destroyed" ["windowId" .= (3 :: Int)]
    event brain "hotkey-pressed" ["hotkeyId" .= (1 :: Int)]
    event brain "menu-toggle-debug" []
    _ <- through brain (\o -> parseMaybe (.: "cmd") o == Just ("set-debug-overlays" :: Text))
    afterIgnored <- readFile (brainHome brain </> "counts")
    unless (afterIgnored == show (reclaimOriginCap, 64 :: Int, True, True, True, False)) $
        fail ("Destroying an ignored window must drop it and its metadata without touching placement history. Observed " ++ afterIgnored)
    event brain "window-created" (window 5 "routed")
    routed <- through brain (\o -> parseMaybe (.: "cmd") o == Just ("set-overlay-state" :: Text))
    let routedWindow o = (,,) <$> o .: "windowId" <*> o .: "workspaceTag" <*> o .: "isFloating"
        entries o = do
            snap <- o .: "snapshot"
            hidden <- snap .: "hiddenWorkspaces"
            wins <- concat <$> mapM (.: "windows") (hidden :: [Object])
            mapM routedWindow (wins :: [Object])
        routes = concat (mapMaybe (parseMaybe entries) routed) :: [(Word32, Text, Bool)]
    unless (filter (\(n,_,_) -> n == 5) routes == [(5,"2",True)]) $
        fail ("Expected right-to-left shifts to finish on workspace 2 with window 5 floating. Observed " ++ show routes)
  where
    whole = Rectangle 0 0 1200 800

check :: String -> [(Word32, Rectangle)] -> [Object] -> IO ()
check phase expected commands = do
    let frame o = (,) <$> o .: "windowId" <*> o .: "frame"
        frames = mapMaybe (parseMaybe (\o -> o .: "frames" >>= traverse frame)) commands
        snapshot o = (,) <$> o .: "debugOverlays" <*> o .: "ignoredWindows"
        snapshots = mapMaybe (parseMaybe (\o -> o .: "snapshot" >>= snapshot)) commands
    unless (frames == [expected] && snapshots == [(False, [WindowRef 3 42])]) $
        fail (phase ++ " expected one layout " ++ show expected
              ++ ", debug off and only window 3 ignored, got " ++ show (frames, snapshots))
