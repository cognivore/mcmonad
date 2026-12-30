-- | One publisher, one shared mirror, one file writer. The scheduler
-- selects a revision under the same lock that holds it through both writes.
module MCMonad.Runtime.StateFile
    ( maybeSaveState, saveNow, flushSnapshot
    , currentSnapshot, saveStateIO, loadStateIO, loadExtrasIO
    , keepStateCopy, getConfigDir, getStateFile, pidAlive
    ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, catch)
import Control.Monad (void)
import qualified Data.ByteString.Lazy as LBS
import Data.IORef (IORef)
import Data.Int (Int32)
import qualified Data.Set as S
import Data.Time.Clock (getCurrentTime)
import System.Directory (copyFile, doesFileExist, getHomeDirectory)
import System.FilePath ((</>))
import System.IO (readFile')
import System.IO.Unsafe (unsafePerformIO)
import System.IO.Error (ioeGetErrorType, isPermissionError)
import qualified System.Posix.Files as Posix
import System.Posix.Signals (nullSignal, signalProcess)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Persistence
    ( SerialState(..), persistenceVersion, windowSetToSerial, mergePending
    , StateExtras(..), noExtras, encodeExtras, decodeExtras, pruneExtras, snapshotLayouts
    )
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
            publish (Snapshot.Deferred armed enqueue)
  where
    enqueue work = void $ forkIO $ do
        threadDelay (round (Snapshot.saveThrottleSeconds * 1000000))
        work

-- | The timer extension and Mod-q bypass the throttle but share the mirror.
saveNow :: M ()
saveNow = publish Snapshot.Immediate

publish :: Snapshot.Timing -> M ()
publish timing = do
    snap <- currentSnapshot
    ref <- asks latestSnapshot
    io $ Snapshot.publish stateWriter ref timing snap

-- | Called on socket loss, graceful shutdown or a failed event loop.
flushSnapshot :: IORef (Maybe StateSnapshot) -> IO ()
flushSnapshot = Snapshot.flush stateWriter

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
saveStateIO = Snapshot.writeNow stateWriter

stateWriter :: Snapshot.Writer StateSnapshot
stateWriter = Snapshot.Writer (withMVar stateWriteLock . const) writeStateFiles

-- | The two files are individually replaced. A pending window is written
-- back to its workspace even before the daemon confirms it on this run.
writeStateFiles :: StateSnapshot -> IO ()
writeStateFiles snap = do
    let ws = mergePending (snPending snap) (snWindowSet snap)
        snapshot = windowSetToSerial ws (snAffinity snap)
                                     (snTimers snap) (snNextTimerId snap)
        extras = pruneExtras
            (S.fromList (map W.tag (W.workspaces ws)))
            (S.fromList (W.allWindows ws))
            (StateExtras (snLearned snap) (snNativeFloats snap)
                         (Just (snapshotLayouts (snLayoutDefault snap) ws)))
    sf <- getStateFile
    (do writeFileAtomic (extrasFileFor sf) (LBS.writeFile `flip` encodeExtras extras)
        writeFileAtomic sf (`writeFile` show snapshot))
        `catch` \e ->
            logTS $ "mcmonad: could not finish saving the desktop. The last restart state may be stale. "
                ++ "Check permissions and free space for the config directory. " ++ show (ioeGetErrorType e)

-- | Serialises writes of the state files within this process. The brain is
-- their only writer, but it writes from more than one thread.
stateWriteLock :: MVar ()
stateWriteLock = unsafePerformIO (newMVar ())
{-# NOINLINE stateWriteLock #-}

-- | Write a file so that a reader sees either the old contents or the new,
-- never a partial write: fill a temporary file beside it, make it private,
-- and rename it into place.
writeFileAtomic :: FilePath -> (FilePath -> IO ()) -> IO ()
writeFileAtomic path fill = do
    let tmp = path ++ ".tmp"
    fill tmp
    Posix.setFileMode tmp 0o600
    Posix.rename tmp path

-- | Keep a copy of the state file as it is on disk now, under
-- @mcmonad.state@ plus the given suffix. For the moments when this start
-- is about to save something that holds less than the file does.
keepStateCopy :: String -> IO ()
keepStateCopy suffix = do
    sf <- getStateFile
    (do copyFile sf (sf ++ suffix)
        Posix.setFileMode (sf ++ suffix) 0o600
        logTS $ "mcmonad: kept a copy of the saved state at " ++ sf ++ suffix)
        `catch` \e ->
            logTS $ "mcmonad: could not keep " ++ sf ++ suffix ++ ": " ++ show (e :: IOException)

-- | The file beside the state file that holds 'StateExtras'.
extrasFileFor :: FilePath -> FilePath
extrasFileFor = (++ ".extras")

-- | Read the state saved beside the main file. A missing file is the
-- ordinary first start after an upgrade from a brain that never wrote one,
-- and yields 'noExtras'. A file that cannot be read or understood is moved
-- aside to @.extras.bak@ and reported; what it held (which screen hidden
-- workspaces prefer, which windows are native floats) is then unknown, and
-- 'noExtras' says so.
loadExtrasIO :: IO StateExtras
loadExtrasIO = do
    ef <- extrasFileFor <$> getStateFile
    exists <- doesFileExist ef
    if not exists then return noExtras else
        (do bytes <- LBS.readFile ef
            case decodeExtras bytes of
                Right extras -> return extras
                Left err -> do
                    logTS $ "mcmonad: " ++ ef ++ " not understood (" ++ err ++ "); moving to .bak"
                    Posix.rename ef (ef ++ ".bak")
                    return noExtras)
            `catch` \e -> do
                logTS $ "mcmonad: could not read " ++ ef ++ ": " ++ show (e :: IOException)
                return noExtras

-- | Read the saved state from disk, if any. Returns 'Nothing' when:
--
--   * the file doesn't exist (first-ever run on this user);
--   * the file fails to parse (older format, hand-edited, corrupt);
--   * the @ssVersion@ field is unsupported (version 3 is migrated on save).
--
-- In the failure cases, the stale file is moved aside to
-- @mcmonad.state.bak@ so the next 'saveStateIO' doesn't overwrite
-- what might be the only copy the user has — they can recover it
-- manually if they want.
--
-- On success the snapshot just loaded is also copied to
-- @mcmonad.state.prev@. The first save of the new session overwrites
-- @mcmonad.state@ with whatever the restore produced; if that ever
-- turns out to be wrong, the previous session's last snapshot is
-- still on disk to recover from by hand.
loadStateIO :: IO (Maybe (SerialState WindowRef))
loadStateIO = do
    sf <- getStateFile
    exists <- doesFileExist sf
    if not exists
        then return Nothing
        else (do
            contents <- readFile' sf
            case reads contents of
                [(saved, _)]
                    | ssVersion saved `elem` [3, persistenceVersion] -> do
                        logTS $
                            "mcmonad: loaded saved state from " ++ sf
                        keepPrevious sf contents
                        return (Just saved)
                _ -> do
                    logTS $
                        "mcmonad: saved state at " ++ sf
                        ++ " is unreadable or has wrong version; moving to .bak"
                    Posix.rename sf (sf ++ ".bak")
                    return Nothing)
            `catch` \e -> do
                -- Could not even read it. The next save would replace it,
                -- so move it aside first; a rename needs no read access.
                logTS $
                    "mcmonad: state load failed: " ++ show (e :: IOException)
                    ++ "; moving the file to .bak"
                Posix.rename sf (sf ++ ".bak") `catch` \e' ->
                    logTS $ "mcmonad: could not move it aside: " ++ show (e' :: IOException)
                return Nothing
  where
    keepPrevious sf contents = do
        let prev = sf ++ ".prev"
            tmp  = prev ++ ".tmp"
        (do writeFile tmp contents
            Posix.setFileMode tmp 0o600
            Posix.rename tmp prev)
            `catch` \e ->
                logTS $ "mcmonad: could not keep " ++ prev
                    ++ ": " ++ show (e :: IOException)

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

-- | The mcmonad config directory: @~\/.config\/mcmonad@.
getConfigDir :: IO FilePath
getConfigDir = do
    home <- getHomeDirectory
    return (home </> ".config" </> "mcmonad")

-- | Path to the serialised state file for transparent restart.
getStateFile :: IO FilePath
getStateFile = (</> "mcmonad.state") <$> getConfigDir
