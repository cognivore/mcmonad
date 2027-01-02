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
    , reclaimOrigin, reclaimOriginCap, unmanagedOrigin, windowMetadata
    , pendingRestore, pendingScratchpad, reveal, scratchpads, showSpotlight )

import Replay

main :: IO ()
main = replayWith config "manage hooks" replay
  where
    config = defaultConfig
        { layoutHook = Layout Full
        , manageHook = hook
        , mcKeys = const (Map.fromList [((0,0), fill), ((0,1), report), ((0,2), arm),
                                        ((0,3), inspect), ((0,4), reserve),
                                        ((0,5), reveal (WindowRef 3 42))])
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

    reserve = modify $ \s -> s { pendingRestore = Map.singleton (WindowRef 9 42)
                                       (PendingWindow "3" [] True Nothing) }
    arm = modify $ \s -> s { pendingScratchpad = Just "test" }
    inspect = do
        waiting <- gets pendingScratchpad
        pad <- gets (Map.lookup "test" . scratchpads)
        showSpotlight (show (waiting, pad))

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
    let named = window 1 "broken" ++ ["title" .= ("paper" :: Text), "bundleId" .= ("test.app" :: Text)]
    opened <- startWith brain (map object [named, window 2 "native", window 3 "ignored"])
    check "startup" [(1, whole), (2, popup)] opened
    -- Check the payload the launcher and menu receive, including ordering,
    -- missing metadata, and the absence of titles on ignored windows.
    let startup snap = do
            [screen] <- snap .: "screens"
            (,) <$> screen .: "windows" <*> snap .: "ignoredWindows"
        row :: Word32 -> Text -> Maybe Text -> Maybe Text -> Rectangle -> Bool -> Bool -> Value
        row n app title bundle rect focused floating = object
            [ "windowId" .= n, "pid" .= (42 :: Int), "workspaceTag" .= ("1" :: Text)
            , "appName" .= app, "title" .= title, "bundleId" .= bundle
            , "frame" .= rect, "isFocused" .= focused, "isFloating" .= floating
            ]
        visible = [row 2 "native" Nothing Nothing (Rectangle 0 0 0 0) True True,
                   row 1 "broken" (Just "paper") (Just "test.app") whole False False]
        ignoredAtStartup = [object ["windowId" .= (3 :: Int), "pid" .= (42 :: Int)]]
    case mapMaybe (parseMaybe (.: "snapshot")) opened of
        [snap] | parseMaybe startup snap == Just (visible, ignoredAtStartup) -> pure ()
        _ -> fail "The startup overlay lost a placement or attributed one window's metadata to another."

    -- Ignored windows are outside workspace navigation. A config can still
    -- explicitly raise one, and a managed native float remains selectable.
    let waitFor name = through brain (\o -> parseMaybe (.: "cmd") o == Just (name :: Text))
    event brain "menu-focus-window" (window 3 "ignored")
    event brain "hotkey-pressed" ["hotkeyId" .= (5 :: Int)]
    shown <- waitFor "show-windows"
    unless (map (parseMaybe (.: "windows")) shown == [Just [WindowRef 3 42]]) $
        fail "Expected only the explicit raise of ignored window 3."
    event brain "menu-view-workspace" ["tag" .= ("2" :: Text)]
    _ <- waitFor "reveal"
    event brain "menu-focus-window" (window 2 "native")
    selected <- waitFor "reveal"
    let target o = (,) <$> o .: "cmd" <*> parseJSON (Object o)
        nativeFocus = [(cmd, WindowRef 2 42) | cmd <- ["focus-window", "reveal" :: Text]]
    unless (mapMaybe (parseMaybe target) selected == nativeFocus) $
        fail "Expected focus and Space reveal for the managed native float."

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

    let arm = event brain "hotkey-pressed" ["hotkeyId" .= (2 :: Int)]
        inspect = do
            event brain "hotkey-pressed" ["hotkeyId" .= (3 :: Int)]
            through brain (\o -> parseMaybe (.: "cmd") o == Just ("show-spotlight" :: Text))
        receipt :: [Object] -> [String]
        receipt = mapMaybe (parseMaybe (.: "mode"))
        snapshots = length . filter (\o -> parseMaybe (.: "cmd") o == Just ("set-overlay-state" :: Text))
        placed = mapMaybe (parseMaybe (\o -> o .: "frames" >>= traverse
            (\w -> (,) <$> w .: "windowId" <*> w .: "frame"))) :: [Object] -> [[(Word32, Rectangle)]]
        pending = [show (Just "test" :: Maybe String, Nothing :: Maybe WindowRef)]
        claimed = [show (Nothing :: Maybe String, Just (WindowRef 6 42))]
    arm
    -- The hook for this window fails after a state edit. Its fallback
    -- still needs the scratchpad placement, without an intermediate tile.
    event brain "window-created" (window 6 "broken")
    first <- inspect
    let reports = [frame | batch <- placed first, (6, frame) <- batch]
    unless (receipt first == claimed && snapshots first == 1
            && reports == [Rectangle 120 40 960 480]) $
        fail ("Expected a single scratchpad placement, got " ++ show (receipt first, snapshots first, reports))
    event brain "window-destroyed" ["windowId" .= (6 :: Int)]
    _ <- inspect
    arm
    event brain "window-created" (window 1 "broken")
    duplicate <- inspect
    event brain "window-created" (window 7 "ignored")
    ignored <- inspect
    unless (receipt duplicate == pending && snapshots duplicate == 0
            && receipt ignored == pending && snapshots ignored == 1) $
        fail ("Only a new managed window may claim a scratchpad. Observed "
            ++ show (receipt duplicate, snapshots duplicate, receipt ignored, snapshots ignored))
    event brain "window-created" (window 6 "broken")
    restored <- inspect
    unless (receipt restored == pending && snapshots restored == 1) $
        fail "An exact reclaim must use the recorded placement without taking the pending scratchpad."
    event brain "window-created" (window 8 "broken")
    next <- inspect
    unless (receipt next == [show (Nothing :: Maybe String, Just (WindowRef 8 42))] && snapshots next == 1) $
        fail "The next fresh arrival must consume the pending scratchpad exactly once."

    -- A returning document and a closing sibling share a process, not a
    -- placement. The broken hook cannot put the document back on its own.
    let close n = ("window-destroyed", ["windowId" .= (n :: Int)])
        back n = ("window-created", window n "broken")
        depart n = burst brain [close n] >> inspect
        checkHome order expected steps = do
            burst brain steps
            replies <- inspect
            let rows = mapMaybe (parseMaybe entries) replies :: [[(Word32, Text, Bool)]]
            case reverse rows of
                final:_ | expected `elem` final -> pure ()
                _ -> fail ("Lost the window's workspace after " ++ order ++ ". Observed " ++ show rows)
    _ <- depart 5
    checkHome "close then create" (5,"2",True) [close 1, back 5]
    _ <- depart 5
    checkHome "create then close" (5,"2",True) [back 5, close 6]
    event brain "hotkey-pressed" ["hotkeyId" .= (4 :: Int)]
    _ <- inspect
    checkHome "a delayed enumeration" (9,"3",False) [back 9, close 8]
    checkHome "a real replacement" (10,"2",True) [close 5, back 10]

    -- Neither observation can start a swap. Reading ahead on it would
    -- swallow the real pair queued immediately behind it.
    let firstApp = ("window-created",
            ["windowId" .= (11::Int), "pid" .= (99::Int), "appName" .= ("broken"::Text), "frame" .= popup])
    checkHome "an unrelated app opened" (12,"2",True) [firstApp, close 10, back 12]
    checkHome "a native popup closed" (13,"2",True) [close 2, close 12, back 13]

    burst brain [close 13, ("window-created", window 7 "ignored")]
    stillIgnored <- inspect
    let hiddenRows = concat (mapMaybe (parseMaybe entries) stillIgnored) :: [(Word32, Text, Bool)]
    unless (snapshots stillIgnored == 2 && all (\(n,_,_) -> n /= 7) hiddenRows) $
        fail ("An ignored window took a managed sibling's slot. Observed " ++ show hiddenRows)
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
