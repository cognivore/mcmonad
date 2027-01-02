-- | One publisher, one shared mirror, one file writer. The scheduler
-- selects a revision under the same lock that holds it through both writes.
module MCMonad.Runtime.StateFile
    ( maybeSaveState, saveNow, saveBeforeRestart, flushSnapshot
    , currentSnapshot, saveStateIO, loadStateIO, loadExtrasIO
    , keepStateCopy, getConfigDir, getStateFile, pidAlive
    , loadRestore
    ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (ArithException(RatioZeroDenominator), Exception, IOException,
                          SomeAsyncException, SomeException, catch, catchJust, evaluate, fromException,
                          mask, throwIO, try, tryJust)
import Control.Monad (guard, unless, void, when)
import Data.Bifunctor (first)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as LBS
import Data.Char (toLower)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (toList)
import Data.Int (Int32)
import Data.List (partition)
import Data.Maybe (isJust)
import qualified Data.Set as S
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Data.Time.Clock (getCurrentTime)
import Data.Traversable (for)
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
import MCMonad.Kernel (ensureUnique, stackWindows)
import MCMonad.Kernel.Geometry (validFrame)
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
    def <- asks layoutDefault
    gets $ \s -> StateSnapshot
        { snWindowSet     = windowset s
        , snLayoutDefault = def
        , snAffinity      = visibleAffinities (windowset s)
        , snLearned       = learnedAffinity s
        , snNativeFloats  = nativeFloats s
        , snTimers        = timers s
        , snNextTimerId   = nextTimerId s
        , snPending       = pendingRestore s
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
            (S.fromList (stackWindows ws))
            (StateExtras (snLearned snap) (snNativeFloats snap)
                         (Just (snapshotLayouts (snLayoutDefault snap) ws)))
    (sf, ef) <- statePaths profile
    staged sf (LBS.fromStrict (Text.encodeUtf8 (Text.pack (show snapshot)))) $ \tmp -> do
        writeAtomic ef (encodeExtras extras)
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
keepStateCopy suffix = exclusive $ storing Preserve $ do
    when (null suffix || any (`elem` "/\0") suffix
          || map toLower suffix `elem` [".extras", ".prev", ".extras.prev"]) $
        throwIO UnsafeSuffix
    paths@(sf, ef) <- statePaths Desktop
    saved <- readSaved sf >>= maybe (throwIO MissingSource) pure
    readSaved ef >>= preserveCopy paths suffix saved

preserveCopy :: (FilePath, FilePath) -> String -> BS.ByteString -> Maybe BS.ByteString -> IO ()
preserveCopy (sf, ef) suffix saved extras = do
    void (preserve (sf ++ suffix) saved)
    mapM_ (preserve (ef ++ suffix)) extras
    report "Saved a recovery copy before dropping workspace assignments."

statePaths :: Profile -> IO (FilePath, FilePath)
statePaths profile = (\sf -> (sf, sf ++ ".extras")) <$> stateFile profile

writeAtomic :: FilePath -> LBS.ByteString -> IO ()
writeAtomic path bytes = staged path bytes (`Posix.rename` path)

-- | Only the previous-session checkpoint rolls forward. Recovery files
-- (.bak and .unknown-workspaces) are never rotated or overwritten.
checkpoint :: FilePath -> BS.ByteString -> IO ()
checkpoint path bytes = storing Preserve $
    writeAtomic (path ++ ".prev") (LBS.fromStrict bytes)

data Rejection
    = BadEncoding | BadRecord | UnknownVersion Int | BadFraction
    | RepeatedTag | ConflictingScreens | RepeatedWindow | NullWindow | InvalidOwner
    | RepeatedTimer | InvalidSequence | InvalidTime | InvalidFloat
    | OrphanedExtras | BadExtras

-- A diagnosis may identify the broken relation, never user-authored
-- workspace names, timer labels, paths or decoder excerpts.
explain :: Rejection -> String
explain BadEncoding = "The snapshot is not UTF-8."
explain BadRecord = "The snapshot is incomplete or malformed."
explain (UnknownVersion v) = "Snapshot version " ++ show v ++ " is unsupported."
explain BadFraction = "A floating coordinate has a zero denominator."
explain InvalidFloat = "A saved floating frame has a negative extent or a non-finite edge."
explain RepeatedTag = "A workspace has more than one saved stack."
explain ConflictingScreens = "A saved workspace is assigned to multiple displays."
explain RepeatedWindow = "The same window and owner occupy multiple stack positions."
explain NullWindow = "A stack contains the null window ID."
explain InvalidOwner = "A saved window needs a positive process ID to check its owner."
explain RepeatedTimer = "Multiple running timers share the same ID."
explain InvalidSequence = "Timer IDs must be positive and precede the next ID."
explain InvalidTime = "A timer deadline or interval cannot be rendered as a countdown."
explain OrphanedExtras = "There is no usable main snapshot for the extras."
explain BadExtras = "The extras are malformed or use an unsupported version."

quarantine :: FilePath -> BS.ByteString -> Rejection -> IO ()
quarantine path bytes reason = storing Preserve $ do
    name <- preserve (path ++ ".bak") bytes
    removeFile path
    report $ "Cannot restore " ++ takeFileName path
        ++ ". " ++ explain reason ++ " Starting without it. The original bytes are in " ++ name ++ "."

-- | Read, admit and checkpoint one state file, returning its value and bytes.
-- Missing or rejected files run @onUnusable@ first (used to quarantine
-- orphaned extras before setting aside a bad main file).
loadFile :: FilePath -> (BS.ByteString -> IO (Either Rejection a)) -> IO () -> IO (Maybe (a, BS.ByteString))
loadFile path decode onUnusable = readSaved path >>= maybe (onUnusable >> pure Nothing) admit
  where
    admit bytes = decode bytes >>= either reject accept
      where
        accept value = checkpoint path bytes >> pure (Just (value, bytes))
        reject reason = onUnusable >> quarantine path bytes reason >> pure Nothing

loadMain :: (FilePath, FilePath) -> IO (Maybe (SerialState WindowRef, BS.ByteString))
loadMain (sf, ef) = loadFile sf parseSnapshot $
    readSaved ef >>= mapM_ (\extras -> quarantine ef extras OrphanedExtras)

loadExtras :: FilePath -> IO (Maybe (StateExtras, BS.ByteString))
loadExtras ef = loadFile ef (pure . first (const BadExtras) . decodeExtras . LBS.fromStrict) (pure ())

withSaved :: Profile -> ((FilePath, FilePath) -> IO a) -> IO a
withSaved profile readFiles = exclusive $ storing Restore (statePaths profile >>= readFiles)

loadExtrasIO :: IO StateExtras
loadExtrasIO = withSaved Desktop $ \(_, ef) -> maybe noExtras fst <$> loadExtras ef

-- | Keep the exact bytes before restoring or starting afresh. The launcher
-- skips loadExtrasIO when the main file is missing or unusable, so protect
-- orphaned extras here too. A failed read or backup aborts launch before
-- the first snapshot can replace the user's only copy.
loadStateIO :: IO (Maybe (SerialState WindowRef))
loadStateIO = withSaved Desktop $ \paths -> fmap fst <$> loadMain paths

-- | Read startup state and extras under one lock, sharing their bytes when
-- a config change would drop windows on workspaces this config lacks.
loadRestore :: Profile -> S.Set String -> IO (Maybe (SerialState WindowRef, StateExtras))
loadRestore profile tags = withSaved profile $ \paths@(_, ef) -> do
    admitted <- loadMain paths
    for admitted $ \(raw, sfBytes) -> do
        loadedExtras <- loadExtras ef
        let known = (`S.member` tags) . fst
            (kept, removed) = partition known (ssStacks raw)
            lost = length (filter (isJust . snd) removed)
            current = case kept of
                (tag, _):_ | S.notMember (ssCurrentTag raw) tags -> tag
                _ -> ssCurrentTag raw
        when (lost > 0) $ do
            report $ "WARNING: the saved state has windows on " ++ show lost
                ++ " workspace(s) this config does not define; their windows will be placed as new"
            preserveCopy paths ".unknown-workspaces" sfBytes (snd <$> loadedExtras)
        pure (raw { ssStacks = kept, ssCurrentTag = current
                  , ssAffinity = filter known (ssAffinity raw) }
             , maybe noExtras fst loadedExtras)

-- Check the raw zippers before rebuilding maps or removing absent windows.
-- Pending placements share the file with live ones. A reused window number
-- with a different owner is a distinct identity until live enumeration.
parseSnapshot :: BS.ByteString -> IO (Either Rejection (SerialState WindowRef))
parseSnapshot bytes = catchJust (guard . (== RatioZeroDenominator))
    (evaluate decoded) (const (pure (Left BadFraction)))
  where
    decoded = do
        text <- first (const BadEncoding) (Text.decodeUtf8' bytes)
        state <- maybe (Left BadRecord) Right (readMaybe (Text.unpack text))
        let version = ssVersion state
            refs = [w | (_, Just z) <- ssStacks state, w <- toList z]
            ids = map tmId (ssTimers state)
            next = ssNextTimerId state
        unless (version `elem` [3, persistenceVersion]) (Left (UnknownVersion version))
        ensureUnique (const RepeatedTag) (map fst (ssStacks state))
        -- Repeated hints and a display shared by many tags are fine. Even
        -- a tag with no saved stack can be configured on the next launch.
        ensureUnique (const ConflictingScreens) (map fst (nubOrd (ssAffinity state)))
        when (any ((== 0) . wrWindowId) refs) (Left NullWindow)
        when (any ((<= 0) . wrPid) refs) (Left InvalidOwner)
        ensureUnique (const RepeatedWindow) refs
        ensureUnique (const RepeatedTimer) ids
        unless (next > 0 && all (\n -> n > 0 && n < next) ids) (Left InvalidSequence)
        unless (all validTimer (ssTimers state)) (Left InvalidTime)
        unless (all validFloat (ssFloating state)) (Left InvalidFloat)
        pure state

    -- Force even orphan coordinates here, while a lazy zero denominator
    -- can still be attributed to this file. Check signs before rounding.
    validFloat (_, (x,y,w,h)) = w >= 0 && h >= 0
        && validFrame (Rectangle (fromRational x) (fromRational y) (fromRational w) (fromRational h))
    validTimer t = fitsCountdown (tmFireAt t) && all fitsCountdown (tmDurationSec t)

-- | Is a process with this pid still running?
--
-- The one piece of positive evidence the restore can get about a
-- saved window the daemon did not enumerate: a window cannot outlive
-- its process, so a dead pid means a dead window, while a live pid
-- means nothing either way and the window stays pending. POSIX
-- @kill(2)@ with the null signal — the same portable process-table
-- access 'spawn' and 'restart' already rely on, not a macOS API.
-- Permission denied still means the process exists. Zero and negative
-- selectors address groups or sets of processes and are never probed.
pidAlive :: Int32 -> IO Bool
pidAlive pid | pid <= 0 = pure False
pidAlive pid =
    (signalProcess nullSignal (fromIntegral pid) >> return True)
        `catch` \e -> return (isPermissionError (e :: IOException))

-- | Existing configs use the desktop's restart file.
getStateFile :: IO FilePath
getStateFile = stateFile Desktop
