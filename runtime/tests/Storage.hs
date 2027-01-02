{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Main (main) where

import Control.Exception
import Control.Monad (forM_, unless)
import Data.Bits ((.&.))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.List (isInfixOf, isPrefixOf, sort)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import System.Directory
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), takeDirectory, takeFileName)
import System.IO (readFile')
import qualified System.Posix.Files as Posix
import System.Posix.Temp (mkdtemp)
import Text.Read (readMaybe)

import "mcmonad-runtime" MCMonad.Core
    ( Rectangle(..), ScreenDetail(..), ScreenId(..), StateSnapshot(..), Timer(..), WindowRef(..) )
import "mcmonad-runtime" MCMonad.Persistence
import "mcmonad-runtime" MCMonad.Runtime.Config (layoutHook, minimalConfig)
import "mcmonad-runtime" MCMonad.Runtime.Operations
    ( getStateFile, keepStateCopy, loadExtrasIO, loadStateIO, pidAlive, saveStateIO )
import qualified MCMonad.Runtime.Action as Action

main :: IO ()
main = bracket (Posix.setFileCreationMask 0) Posix.setFileCreationMask $ \_ -> do
    isolated compatibility
    isolated pendingIdentity
    forM_ [0, -1, -42, minBound] $ \pid ->
        pidAlive pid >>= expect "a process group cannot be a window owner" False
    mapM_ (isolated . reject) broken
    isolated recovery
    isolated refusal
    isolated failedSave
    putStrLn "Private snapshots, v3/v4 restore, identity and timer checks, and recovery copies passed."

-- Check the public path resolver before any operation that can write.
isolated :: (FilePath -> IO ()) -> IO ()
isolated test = do
    tmp <- getTemporaryDirectory
    bracket (mkdtemp (tmp </> "mcstate")) removeDirectoryRecursive $ \home ->
        bracket (lookupEnv "HOME") (maybe (unsetEnv "HOME") (setEnv "HOME")) $ \_ -> do
            setEnv "HOME" home
            sf <- getStateFile
            expect "isolated home" (home </> ".config" </> "mcmonad" </> "mcmonad.state") sf
            createDirectoryIfMissing True (takeDirectory sf)
            test sf

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect label wanted got = unless (wanted == got) $
    fail (label ++ " expected " ++ show wanted ++ ", observed " ++ show got)

refuses :: String -> IO a -> IO ()
refuses reason action = do
    result <- try @SomeException action
    case result of
        Left e | reason `isInfixOf` displayException e -> pure ()
               | otherwise -> throwIO e
        Right _ -> fail ("The unsafe operation was allowed. Expected " ++ reason)

private :: FilePath -> IO ()
private path = do
    mode <- Posix.fileMode <$> Posix.getFileStatus path
    expect "state permissions under umask 0" 0o600 (mode .&. 0o777)

saved :: SerialState WindowRef
saved = SerialState 4 [("1",Just (SerStack (WindowRef 22 42) [] []))] "1" [] []
    [Timer 5 "synthetic" 2000000000 "1" Nothing] 6

snapshot :: StateSnapshot
snapshot = StateSnapshot ws (Text.pack (show layout)) mempty mempty mempty (ssTimers saved) 6 mempty
  where
    layout = layoutHook minimalConfig
    ws = serialToWindowSet layout ["1"] [(S 0, SD (Rectangle 0 0 800 600))] saved

compatibility :: FilePath -> IO ()
compatibility sf = do
    let ef = sf ++ ".extras"
        legacy = "SerialState {ssVersion = 3, ssStacks = [(\"1\",Nothing)], ssCurrentTag = \"1\", "
              ++ "ssFloating = [], ssAffinity = [], ssTimers = [Timer {tmId = 5, "
              ++ "tmLabel = \"synthetic\", tmFireAt = 2000000000.0, tmWorkspace = \"1\"}], ssNextTimerId = 6} \n\t"
    loadStateIO >>= expect "missing main" Nothing
    loadExtrasIO >>= expect "missing extras" noExtras
    writeFile sf legacy
    -- Fixed-name temporary files may belong to a different generation.
    let canary = sf ++ ".canary"
    writeFile canary "unchanged"
    forM_ [sf, ef, sf ++ ".prev", ef ++ ".prev"] $ \path ->
        Posix.createSymbolicLink canary (path ++ ".tmp")
    loadStateIO >>= expect "legacy timer" (Just saved { ssVersion = 3, ssStacks = [("1",Nothing)] })
    readFile' (sf ++ ".prev") >>= expect "original bytes" legacy
    saveStateIO snapshot
    loadStateIO >>= expect "v4 after save" (Just saved)
    extras <- loadExtrasIO
    expect "layout metadata restored" (Just (snapshotLayouts (snLayoutDefault snapshot) (snWindowSet snapshot)))
        (seLayouts extras)
    readFile' (sf ++ ".prev") >>= expect "rolling snapshot" (show saved)
    LBS.readFile (ef ++ ".prev") >>= expect "rolling extras" (encodeExtras extras)
    mapM_ private [sf, ef, sf ++ ".prev", ef ++ ".prev"]
    readFile' canary >>= expect "old temporary symlink target" "unchanged"

-- A live window can reuse a pending window's number under a new process.
-- Exercise the writer's actual pending merge, then read its output back.
pendingIdentity :: FilePath -> IO ()
pendingIdentity sf = do
    let old = WindowRef 22 41
        live = WindowRef 22 42
        previous = saved { ssStacks = [("1", Just (SerStack old [] []))] }
        ws = serialToWindowSet () ["1"] [(S 0, SD (Rectangle 0 0 800 600))] previous
        (_, pending) = partitionPending mempty ws
        merged = saved { ssStacks = [("1", Just (SerStack old [] [live]))] }
    saveStateIO snapshot { snPending = pending }
    loadStateIO >>= expect "reused window ID with pending predecessor" (Just merged)

    -- A stale current tag, unplugged displays, shared screen hints and
    -- orphaned floating entries are handled by the workspace rebuilder.
    let legacy = merged
            { ssVersion = 3, ssCurrentTag = "removed"
            , ssStacks = ssStacks merged ++ [("2", Just (SerStack (WindowRef 23 42) [] []))]
            , ssFloating = [(WindowRef 33 43, (-1,0,1,1))]
            , ssAffinity = [("1", 0), ("1", 0), ("2", 0), ("removed", 0), ("disconnected", 7)]
            , ssTimers = [Timer 2 "" 0 "removed" Nothing, Timer 5 "" 1 "1" (Just 0.5)]
            }
    writeFile sf (show legacy)
    loadStateIO >>= expect "stale hints, expired timers and gaps in issued IDs" (Just legacy)

broken :: [(String, SerialState WindowRef)]
broken =
    [ ("duplicate workspace", saved { ssStacks = ssStacks saved ++ [("1", Nothing)] })
    , ("one stack on two screens", saved { ssAffinity = [("1", 0), ("1", 1)] })
    , ("empty workspace on two displays", saved
        { ssStacks = [], ssAffinity = [("1", 0), ("1", 1)] })
    , ("negative floating width", saved { ssFloating = [(w, (0,0,-1,1))] })
    , ("negative height before rounding", saved { ssFloating = [(w, (0,0,1,-1 / 10^(400 :: Int)))] })
    , ("non-finite floating point origin", saved { ssFloating = [(w, (10^(400 :: Int),0,1,1))] })
    , ("unrepresentable far edge", saved { ssFloating = [(w, (10^(308 :: Int),0,10^(308 :: Int),1))] })
    , ("duplicate window across workspaces", saved
        { ssVersion = 3, ssStacks = ssStacks saved ++ [("2", Just (SerStack other [] [w]))] })
    , ("duplicate in one zipper", stack (SerStack w [other] [other]))
    , ("zero owner", stack (SerStack w [WindowRef 23 0] []))
    , ("negative owner", stack (SerStack w [] [WindowRef 23 (-42)]))
    , ("null window ID", stack (SerStack (WindowRef 0 42) [] []))
    , ("duplicate timer ID", saved { ssTimers = [timer, timer] })
    , ("reused timer ID", saved { ssNextTimerId = tmId timer })
    , ("nonpositive timer ID", timers [timer { tmId = 0 }])
    , ("nonpositive next timer ID", saved { ssTimers = [], ssNextTimerId = 0 })
    , ("nonfinite deadline", timers [timer { tmFireAt = 0/0 }])
    , ("nonfinite duration", timers [timer { tmDurationSec = Just (1/0) }])
    , ("finite duration outside countdown range", timers [timer { tmDurationSec = Just 1e100 }])
    ]
  where
    w = WindowRef 22 42
    other = WindowRef 23 42
    stack z = saved { ssStacks = [("1", Just z)] }
    timer = Timer 5 "synthetic" 2000000000 "1" Nothing
    timers ts = saved { ssTimers = ts }

-- No semantically rejected bytes may replace either last good checkpoint.
-- Keep both originals for recovery, including their exact whitespace.
reject :: (String, SerialState WindowRef) -> FilePath -> IO ()
reject (label, bad) sf = do
    let ef = sf ++ ".extras"
        original = show bad ++ " \n"
    case readMaybe original :: Maybe (SerialState WindowRef) of
        Nothing -> fail (label ++ " must parse before semantic admission")
        Just _ -> pure ()
    writeFile (sf ++ ".prev") (show saved)
    writeFile (ef ++ ".prev") "previous extras"
    writeFile sf original
    LBS.writeFile ef (encodeExtras noExtras)
    loadStateIO >>= expect label Nothing
    readFile' (sf ++ ".prev") >>= expect "retained checkpoint" (show saved)
    readFile' (ef ++ ".prev") >>= expect "retained extras checkpoint" "previous extras"
    readFile' (sf ++ ".bak") >>= expect "state recovery bytes" original
    LBS.readFile (ef ++ ".bak") >>= expect "extras recovery bytes" (encodeExtras noExtras)
    mapM_ private [sf ++ ".bak", ef ++ ".bak"]
    mapM_ (\path -> doesPathExist path >>= expect "bad snapshot set aside" False) [sf, ef]

-- Each retained copy has the original bytes, including invalid encodings.
recovery :: FilePath -> IO ()
recovery sf = do
    let ef = sf ++ ".extras"
        rescue base expected = do
            names <- listDirectory (takeDirectory base)
            let copies = [takeDirectory base </> name | name <- names, takeFileName base `isPrefixOf` name]
            mapM_ private copies
            mapM BS.readFile copies >>= expect "distinct recovery copies" (sort expected) . sort
    LBS.writeFile ef (encodeExtras noExtras)
    let suffix = ".unknown-workspaces"
    refuses "disappeared" (keepStateCopy suffix)
    doesPathExist (ef ++ suffix) >>= expect "no standalone copy of orphaned extras" False
    loadStateIO >>= expect "extras without main" Nothing
    doesPathExist ef >>= expect "orphan set aside" False
    writeFile sf (show saved ++ " garbage")
    BS.writeFile ef "invalid extras"
    loadStateIO >>= expect "trailing bytes" Nothing
    doesPathExist sf >>= expect "invalid state set aside" False
    readFile' (sf ++ ".bak") >>= expect "first recovery copy" (show saved ++ " garbage")
    BS.writeFile sf (BS.pack [255, 0, 42])
    loadStateIO >>= expect "invalid encoding" Nothing
    writeFile sf (show saved { ssVersion = 5 })
    loadStateIO >>= expect "unsupported version" Nothing
    let withRect denominator = "SerialState {ssVersion = 4, ssStacks = [], ssCurrentTag = \"1\", ssFloating = [("
               ++ show (WindowRef 22 42) ++ ",(0 % 1,0 % 1,1 % " ++ denominator ++ ",1 % 1))], "
               ++ "ssAffinity = [], ssTimers = [], ssNextTimerId = 1}"
        badRect = withRect "0"
        bytes = Text.encodeUtf8 . Text.pack
    writeFile sf (withRect "2")
    good <- loadStateIO
    expect "valid rational coordinates" (Just [(WindowRef 22 42, (0,0,1/2,1))]) (ssFloating <$> good)
    writeFile sf badRect
    loadStateIO >>= expect "zero denominator in an otherwise valid record" Nothing
    rescue (sf ++ ".bak")
        [bytes (show saved ++ " garbage"), BS.pack [255,0,42], bytes (show saved { ssVersion = 5 }), bytes badRect]
    saveStateIO snapshot
    BS.writeFile ef "unusable extras"
    loadStateIO >>= expect "standalone main load" (Just saved)
    doesPathExist ef >>= expect "main-only load cannot quarantine extras" True
    BS.readFile ef >>= expect "main-only load cannot rewrite extras" "unusable extras"
    loadExtrasIO >>= expect "invalid extras" noExtras
    rescue (ef ++ ".bak") [LBS.toStrict (encodeExtras noExtras), "invalid extras", "unusable extras"]
    keepStateCopy suffix
    doesPathExist (ef ++ suffix) >>= expect "no copy of missing extras" False
    let opaque = BS.pack [255, 0, 3]
    BS.writeFile ef opaque
    writeFile sf "second"
    keepStateCopy suffix
    BS.writeFile ef "new extras"
    writeFile sf "third"
    keepStateCopy suffix
    rescue (sf ++ suffix) [bytes (show saved), "second", "third"]
    rescue (ef ++ suffix) [opaque, "new extras"]
    readFile' (sf ++ suffix) >>= expect "first main copy keeps its name" (show saved)
    BS.readFile (ef ++ suffix) >>= expect "first extras copy keeps its name" opaque
    readFile' sf >>= expect "copy leaves active state alone" "third"
    BS.readFile ef >>= expect "copy leaves active extras alone" "new extras"

refusal :: FilePath -> IO ()
refusal sf = do
    let ef = sf ++ ".extras"
    writeFile sf (show saved)
    createDirectory (sf ++ ".prev")
    refuses "Could not preserve" loadStateIO
    readFile' sf >>= expect "failed checkpoint retains main" (show saved)
    removeDirectory (sf ++ ".prev")
    LBS.writeFile ef (encodeExtras noExtras)
    createDirectory (ef ++ ".prev")
    refuses "Could not preserve" loadExtrasIO
    LBS.readFile ef >>= expect "failed checkpoint retains extras" (encodeExtras noExtras)
    removeDirectory (ef ++ ".prev")
    removeFile ef
    Posix.createSymbolicLink (ef ++ ".missing") ef
    writeFile sf "malformed"
    refuses "regular file" loadStateIO
    doesPathExist sf >>= expect "blocked extras recovery must not move the main file" True
    readFile' sf >>= expect "blocked extras recovery retains main" "malformed"
    pathIsSymbolicLink ef >>= expect "dangling extras preserved" True
    forM_ ["", ".extras", ".PREV", "/../unsafe"] $ \suffix ->
        refuses "backup suffix" (keepStateCopy suffix)
    listDirectory (takeDirectory sf) >>= expect "no leaked temporary files"
        (sort [takeFileName sf, takeFileName ef]) . sort

-- A directory blocks the sidecar rename after both private files are filled.
-- The launcher's paired-failure path must see the real storage exception.
failedSave :: FilePath -> IO ()
failedSave sf = do
    let ef = sf ++ ".extras"
    writeFile sf "old"
    createDirectory ef
    let flush = saveStateIO snapshot
    refuses "Could not finish saving" (Action.runUntilStopped (pure ()) flush)
    paired <- try @Action.FailedShutdown (Action.runUntilStopped (throwIO (ExitFailure 7)) flush)
    case paired of
        Left (Action.FailedShutdown primary secondary)
            | fromException primary == Just (ExitFailure 7)
            , "Could not finish saving" `isInfixOf` displayException secondary
            , not (sf `isInfixOf` displayException secondary) -> pure ()
        _ -> fail "The event-loop or save failure was lost, swapped or disclosed a private path."
    readFile' sf >>= expect "failed sidecar retains main" "old"
    listDirectory (takeDirectory sf) >>= expect "both staged files cleaned"
        (sort [takeFileName sf, takeFileName ef]) . sort
    removeDirectory ef
    flush
    loadStateIO >>= expect "retry after repair" (Just saved)
