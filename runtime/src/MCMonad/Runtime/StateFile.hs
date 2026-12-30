-- | One publisher, one shared mirror, one file writer. The scheduler
-- selects a revision under the same lock that holds it through both writes.
module MCMonad.Runtime.StateFile
    ( maybeSaveState, saveNow, saveBeforeRestart, flushSnapshot
    , currentSnapshot, saveStateIO, loadStateIO, loadExtrasIO
    , keepStateCopy, getConfigDir, getStateFile, pidAlive
    , loadStateFor, loadExtrasFor, keepStateCopyFor
    ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (ArithException(RatioZeroDenominator), Exception, IOException,
                          SomeAsyncException, SomeException, catch, evaluate, fromException,
                          mask, throwIO, try, tryJust)
import Control.Monad (guard, void, when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Char (toLower)
import Data.Int (Int32)
import qualified Data.Set as S
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Data.Time.Clock (getCurrentTime)
import System.Directory (removeFile)
import System.FilePath (dropExtension, takeFileName)
import System.IO (hClose)
import System.IO.Unsafe (unsafePerformIO)
import System.IO.Error (ioeGetErrorType, isAlreadyExistsError, isDoesNotExistError, isPermissionError)
import qualified System.Posix.Files as Posix
import System.Posix.Signals (nullSignal, signalProcess)
import System.Posix.Temp (mkstemps)
import Text.Read (readMaybe)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Persistence
    ( SerialState(..), persistenceVersion, windowSetToSerial, mergePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras, snapshotLayouts
    )
import MCMonad.Runtime.Profile (Profile(..), getConfigDir, stateFile)
import qualified MCMonad.Runtime.Snapshot as Snapshot

-- | Every edit is published, even when disk I/O can wait.
maybeSaveState :: M ()
maybeSaveState = do
    now <- io getCurrentTime
    due <- gets (Snapshot.due now . lastSaveAt)
    if due
        then do
            modify $ \s -> s { lastSaveAt = Just now }
            saveNow
        else do
            armed <- asks saveArmed
            publish reportSave (Snapshot.Deferred armed enqueue)
  where
    enqueue work = void $ forkIO $ do
        threadDelay (round (Snapshot.saveThrottleSeconds * 1000000))
        work

-- | Preserve each published revision even if the scheduled write has to
-- wait. A disk error cannot undo a display change already sent to the daemon.
saveNow :: M ()
saveNow = publish reportSave Snapshot.Immediate

-- | Mod-q must not replace a running brain with one about to read stale
-- state. Its enclosing hook catches synchronous failures, so report here.
saveBeforeRestart :: M ()
saveBeforeRestart = publish abort Snapshot.Immediate
  where
    abort failure = report ("Restart cancelled. " ++ show failure) >> throwIO failure

publish :: (StateFailure -> IO ()) -> Snapshot.Timing -> M ()
publish recover timing = do
    snap <- currentSnapshot
    ref <- asks latestSnapshot
    profile <- asks stateProfile
    io $ Snapshot.publish (stateWriter profile recover) ref timing snap

-- | The launcher owns the outcome of shutdown, including a simultaneous
-- event-loop failure. Let it see a failed final write.
flushSnapshot :: MConf -> IO ()
flushSnapshot conf = Snapshot.flush (stateWriter (stateProfile conf) throwIO) (latestSnapshot conf)

-- | Gather everything the state file records from 'MState'. The single
-- source for every save site, so they can never disagree about what
-- gets written.
currentSnapshot :: M StateSnapshot
currentSnapshot = do
    ws   <- gets windowset
    def  <- asks layoutDefault
    ts   <- gets timers
    nid  <- gets nextTimerId
    pend <- gets pendingRestore
    learned <- gets learnedAffinity
    natives <- gets nativeFloats
    return StateSnapshot
        { snWindowSet   = ws
        , snLayoutDefault = def
        , snAffinity    = visibleAffinities ws
        , snLearned     = learned
        , snNativeFloats = natives
        , snTimers      = ts
        , snNextTimerId = nid
        , snPending     = pend
        }

-- | Compatibility entry point for a standalone save. The running brain
-- uses publish so that every writer consults its latest snapshot.
saveStateIO :: StateSnapshot -> IO ()
saveStateIO = Snapshot.writeNow (stateWriter Desktop throwIO)

stateWriter :: Profile -> (StateFailure -> IO ()) -> Snapshot.Writer StateSnapshot
stateWriter profile recover = Snapshot.Writer exclusive $ \snap ->
    storing Save (writeStateFiles profile snap) `catch` recover

-- The brain is the sole writer of the config directory. All its writers
-- and recovery copies use one lock. No cross-process transaction is implied.
exclusive :: IO a -> IO a
exclusive = withMVar stateWriteLock . const

stateWriteLock :: MVar ()
stateWriteLock = unsafePerformIO (newMVar ())
{-# NOINLINE stateWriteLock #-}

-- | Prepare both files before publishing either. As in the v3/v4 format
-- each rename is atomic separately. Restore prunes extras against the main
-- file if a stop or failed rename separates the two.
writeStateFiles :: Profile -> StateSnapshot -> IO ()
writeStateFiles profile snap = do
    let ws = mergePending (snPending snap) (snWindowSet snap)
        snapshot = windowSetToSerial ws (snAffinity snap)
                                     (snTimers snap) (snNextTimerId snap)
        extras = pruneExtras
            (S.fromList (map W.tag (W.workspaces ws)))
            (S.fromList (W.allWindows ws))
            (StateExtras (snLearned snap) (snNativeFloats snap)
                         (Just (snapshotLayouts (snLayoutDefault snap) ws)))
    sf <- stateFile profile
    let ef = extrasFileFor sf
    staged sf (LBS.fromStrict (Text.encodeUtf8 (Text.pack (show snapshot)))) $ \tmp -> do
        staged ef (encodeExtras extras) (`Posix.rename` ef)
        Posix.rename tmp sf

data Operation = Save | Restore | Preserve

data StateFailure
    = FileFailure Operation IOException
    | NotRegular FilePath
    | MissingSource
    | UnsafeSuffix
    | CleanupFailed SomeException IOException

instance Exception StateFailure

-- Native causes stay with the owner. Logs omit file contents, decoder
-- diagnostics and absolute paths, which can all include user data.
instance Show StateFailure where
    show (FileFailure operation cause) = case operation of
        Save -> "Could not finish saving the desktop. The restart state may be stale. " ++ reason
        Restore -> "Could not read saved state. Startup stopped before a new save. " ++ reason
        Preserve -> "Could not preserve saved state. Startup stopped before a new save. " ++ reason
      where
        reason = "Check access and free space in the config directory (" ++ show (ioeGetErrorType cause) ++ ")."
    show (NotRegular name) =
        "Expected a regular file for " ++ name ++ ". Startup stopped. Check the entry in the config directory."
    show MissingSource =
        "The saved state disappeared before it could be copied. Startup stopped. Check the config directory."
    show UnsafeSuffix =
        "Cannot use this backup suffix. No copy was made. Choose a distinct filename suffix without slashes."
    show (CleanupFailed primary cleanup) =
        "The state file operation failed (" ++ problem primary ++ ") and temporary file cleanup failed ("
        ++ show (ioeGetErrorType cleanup) ++ "). Check the saved state and private temporary files before restarting."
      where
        problem = maybe "cause withheld" (show . ioeGetErrorType) . fromException

storing :: Operation -> IO a -> IO a
storing operation work = work `catch` (throwIO . FileFailure operation)

reportSave :: StateFailure -> IO ()
reportSave = report . show

report :: String -> IO ()
report message = void $ try @IOException $ logTS ("mcmonad: " ++ message)

-- | mkstemps creates a private, exclusive file in the destination directory.
-- Only its handle is filled. A publisher consumes the name after close.
staged :: FilePath -> LBS.ByteString -> (FilePath -> IO a) -> IO a
staged path bytes commit = mask $ \restore -> do
    (tmp, handle) <- mkstemps (path ++ ".") ".tmp"
    let prepare = do
            restore (LBS.hPut handle bytes) `onFailure` hClose handle
            hClose handle
            restore (commit tmp)
    prepare `onFailure` removeFile tmp

-- Preserve both failures without turning a stop request into a recoverable
-- synchronous error at the user hook boundary.
onFailure :: IO a -> IO () -> IO a
onFailure work cleanup = work `catch` \primary -> do
    result <- try @IOException cleanup
    case result of
        Right () -> throwIO primary
        Left secondary -> do
            let failure = CleanupFailed primary secondary
            case fromException primary :: Maybe SomeAsyncException of
                Nothing -> throwIO failure
                Just _ -> reportSave failure >> throwIO primary

-- | Hard links publish a completed copy without replacing an existing
-- backup. On collision the random suffix of this private file distinguishes
-- the new copy. A second collision fails closed with the original intact.
preserve :: FilePath -> BS.ByteString -> IO FilePath
preserve target bytes = storing Preserve $ staged target (LBS.fromStrict bytes) $ \tmp -> do
    let link name = Posix.createLink tmp name >> pure name
    name <- link target `catch` \e ->
        if isAlreadyExistsError e then link (dropExtension tmp) else throwIO e
    removeFile tmp
    pure (takeFileName name)

-- | Only a missing directory entry means 'first start'. An inaccessible
-- file, directory, pipe or dangling symlink must not authorize a fresh save.
readSaved :: FilePath -> IO (Maybe BS.ByteString)
readSaved path = storing Restore $ do
    status <- tryJust (guard . isDoesNotExistError) (Posix.getSymbolicLinkStatus path)
    case status of
        Left () -> pure Nothing
        Right st | Posix.isRegularFile st -> Just <$> BS.readFile path
                 | otherwise -> throwIO (NotRegular (takeFileName path))

-- | Called before discarding placements on workspaces the active config
-- lacks. The suffix is public API, never a selector for another directory
-- or one of the active files.
keepStateCopy :: String -> IO ()
keepStateCopy = keepStateCopyFor Desktop

keepStateCopyFor :: Profile -> String -> IO ()
keepStateCopyFor profile suffix = exclusive $ storing Preserve $ do
    when (null suffix || any (`elem` "/\0") suffix
          || map toLower suffix `elem` [".extras", ".prev", ".extras.prev"]) $
        throwIO UnsafeSuffix
    sf <- stateFile profile
    let ef = extrasFileFor sf
    saved <- readSaved sf >>= maybe (throwIO MissingSource) pure
    extras <- readSaved ef
    void (preserve (sf ++ suffix) saved)
    mapM_ (preserve (ef ++ suffix)) extras
    report "Saved a recovery copy before dropping workspace assignments."

extrasFileFor :: FilePath -> FilePath
extrasFileFor = (++ ".extras")

-- | Only the previous-session checkpoint rolls forward. Recovery files
-- (.bak and .unknown-workspaces) are never rotated or overwritten.
checkpoint :: FilePath -> BS.ByteString -> IO ()
checkpoint path bytes = storing Preserve $
    staged prev (LBS.fromStrict bytes) (`Posix.rename` prev)
  where
    prev = path ++ ".prev"

quarantine :: FilePath -> BS.ByteString -> IO ()
quarantine path bytes = storing Preserve $ do
    name <- preserve (path ++ ".bak") bytes
    removeFile path
    report $ "Cannot restore " ++ takeFileName path
        ++ ". Starting without it. The original bytes are in " ++ name ++ "."

loadExtrasIO :: IO StateExtras
loadExtrasIO = loadExtrasFor Desktop

loadExtrasFor :: Profile -> IO StateExtras
loadExtrasFor profile = exclusive $ storing Restore $ do
    ef <- extrasFileFor <$> stateFile profile
    saved <- readSaved ef
    case saved of
        Nothing -> pure noExtras
        Just bytes -> case decodeExtras (LBS.fromStrict bytes) of
            Right extras -> checkpoint ef bytes >> pure extras
            Left _ -> quarantine ef bytes >> pure noExtras

-- | Keep the exact bytes before restoring or starting afresh. The launcher
-- skips loadExtrasIO when the main file is missing or unusable, so protect
-- orphaned extras here too. A failed read or backup aborts launch before
-- the first snapshot can replace the user's only copy.
loadStateIO :: IO (Maybe (SerialState WindowRef))
loadStateIO = loadStateFor Desktop

loadStateFor :: Profile -> IO (Maybe (SerialState WindowRef))
loadStateFor profile = exclusive $ storing Restore $ do
    sf <- stateFile profile
    saved <- readSaved sf
    parsed <- maybe (pure Nothing) parse saved
    case (saved, parsed) of
        (Just bytes, Just state) -> checkpoint sf bytes >> pure (Just state)
        _ -> do
            let ef = extrasFileFor sf
            readSaved ef >>= mapM_ (quarantine ef)
            mapM_ (quarantine sf) saved
            pure Nothing
  where
    -- Read Rational can defer a zero-denominator exception until a later
    -- layout pass. Force those coordinates before accepting the checkpoint.
    parse bytes = do
        result <- tryJust (guard . (== RatioZeroDenominator)) (evaluate decoded)
        pure (either (const Nothing) id result)
      where
        decoded = do
            text <- either (const Nothing) Just (Text.decodeUtf8' bytes)
            state <- readMaybe (Text.unpack text)
            guard (ssVersion state `elem` [3, persistenceVersion])
            let forceRect (_, (x,y,w,h)) rest = x `seq` y `seq` w `seq` h `seq` rest
            foldr forceRect () (ssFloating state) `seq` pure state

-- | Is a process with this pid still running?
--
-- The one piece of positive evidence the restore can get about a
-- saved window the daemon did not enumerate: a window cannot outlive
-- its process, so a dead pid means a dead window, while a live pid
-- means nothing either way and the window stays pending. POSIX
-- @kill(2)@ with the null signal — the same portable process-table
-- access 'spawn' and 'restart' already rely on, not a macOS API.
-- @EPERM@ is "exists, not ours": alive.
pidAlive :: Int32 -> IO Bool
pidAlive pid =
    (signalProcess nullSignal (fromIntegral pid) >> return True)
        `catch` \e -> return (isPermissionError (e :: IOException))

-- | Existing configs use the desktop's restart file.
getStateFile :: IO FilePath
getStateFile = stateFile Desktop
