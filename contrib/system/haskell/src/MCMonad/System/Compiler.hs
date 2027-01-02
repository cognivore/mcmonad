-- | One compiler for Mod-q and the bundled --recompile command. The
-- protocol stamp is the launcher's permission to use the binary.
module MCMonad.System.Compiler (withRecompiled, recompileOrFallback) where

import Control.Exception (Exception, IOException, bracket, bracketOnError, mask, mask_, onException, throwIO, try)
import Control.Monad (unless, void, when)
import qualified Data.ByteString.Char8 as BS
import GHC.IO.Handle.Lock (LockMode(ExclusiveLock), hTryLock)
import System.Directory (doesDirectoryExist, doesFileExist, makeAbsolute, removeDirectoryRecursive, removeFile, renameFile)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isPathSeparator, takeDirectory)
import System.Info (arch, os)
import System.IO (IOMode(..), hClose, withBinaryFile)
import System.IO.Error (catchIOError, ioeGetErrorType, isDoesNotExistError, tryIOError)
import System.Posix.Files
import qualified System.Posix.IO as Posix
import System.Posix.Temp (mkdtemp)
import System.Posix.User (getEffectiveUserID)
import System.Process
import System.Timeout (timeout)

import MCMonad.Core (logTS)
import MCMonad.IPC (protocolVersion)
import MCMonad.Runtime.Operations (getConfigDir)

data Phase = Prepare | Compile | Probe | Publish | Restart
data Cleanup = Scratch | Writer

data Failure
    = Busy
    | MissingCompiler
    | InvalidSource
    | InvalidOutput
    | Exited Phase Int
    | ProbeTimeout
    | WrongProtocol
    | FileProblem Phase IOException
    | Recorded Failure
    | NoReport Failure IOException
    | CannotDisable Failure IOException
    | CleanupFailed Failure Cleanup IOException

-- Public logs do not receive the source, paths, process output or the
-- native exception. An owner-only report retains local troubleshooting data.
instance Exception Failure
instance Show Failure where
    show Busy = "another configuration build is in progress. Retry after it finishes."
    show MissingCompiler = "set MCMONAD_GHC to a compiler with the mcmonad library."
    show InvalidSource = "mcmonad.hs must name a regular file."
    show InvalidOutput = "the compiler must produce one regular executable that stays unchanged during the probe."
    show (Exited phase code) = operation phase ++ " failed with exit status " ++ show code ++ "."
    show ProbeTimeout = "the new configuration did not finish its protocol check within five seconds."
    show WrongProtocol = "the new configuration did not report exactly protocol " ++ show protocolVersion ++ "."
    show (FileProblem phase cause) = operation phase ++ " failed (" ++ show (ioeGetErrorType cause) ++ ")."
    show (Recorded problem) = show problem ++ " See ~/.config/mcmonad/recompile.log for details."
    show (NoReport problem cause) =
        show problem ++ " The private report also failed (" ++ show (ioeGetErrorType cause) ++ ")."
    show (CannotDisable problem cause) =
        show problem ++ " Could not disable the custom protocol stamp (" ++ show (ioeGetErrorType cause) ++ ")."
    show (CleanupFailed problem step cause) = show problem ++ " " ++ cleanupFailure step cause

cleanupFailure :: Cleanup -> IOException -> String
cleanupFailure step cause = "Could not " ++ task ++ " (" ++ show (ioeGetErrorType cause)
    ++ "). Check permissions in ~/.config/mcmonad."
  where
    task = case step of
        Scratch -> "remove the temporary build directory"
        Writer -> "close the configuration writer lock"

operation :: Phase -> String
operation Prepare = "preparing the configuration build"
operation Compile = "building mcmonad.hs"
operation Probe   = "checking the new executable"
operation Publish = "installing the executable and protocol stamp"
operation Restart = "starting the replacement process"

at :: Phase -> IO a -> IO a
at phase action = catchIOError action (throwIO . FileProblem phase)

-- A cleanup error cannot retract a published program. Returning failure
-- then would make Home Manager roll back only the applications. Preserve
-- both causes on failure and let cancellation pass through unchanged.
withCleanup :: Cleanup -> IO r -> (r -> IO ()) -> (r -> IO a) -> IO a
withCleanup step acquire release use = mask $ \restore -> do
    resource <- acquire
    let close = release resource
        closeOrWarn = catchIOError close (reportBuild . ("warning: " ++) . cleanupFailure step)
    result <- try (restore (at Prepare (use resource))) `onException` closeOrWarn
    case result of
        Right value -> value <$ closeOrWarn
        Left cause -> do
            catchIOError close (throwIO . CleanupFailed cause step)
            throwIO cause

-- An unavailable diagnostic stream must not block a committed build
-- or keep the writer lock held indefinitely.
reportBuild :: String -> IO ()
reportBuild message = void $ tryIOError $ timeout 250_000 $ logTS ("mcmonad: " ++ message)

-- | A missing source needs no build. Otherwise the callback runs only
-- after publication and a cleanup attempt, still under the writer lock.
withRecompiled :: (Maybe FilePath -> IO ()) -> IO Bool
withRecompiled = runBuild KeepCustom

-- | Only the explicit activation mode may retire a failed configuration.
-- It never restarts a process or deletes a previously working executable.
recompileOrFallback :: IO Bool
recompileOrFallback = runBuild AllowBundled (const (pure ()))

data Policy = KeepCustom | AllowBundled

runBuild :: Policy -> (Maybe FilePath -> IO ()) -> IO Bool
runBuild policy use = do
    outcome <- try $ at Prepare $ do
        root <- getConfigDir >>= makeAbsolute
        let source = root </> "mcmonad.hs"
        present <- catchIOError (True <$ getSymbolicLinkStatus source) $ \err ->
            if isDoesNotExistError err then pure False else ioError err
        if not present then at Restart (use Nothing) else
            withWriter root $ do
                let binary = root </> ("mcmonad-" ++ arch ++ "-" ++ os)
                attempt <- try $ do
                    ghc <- at Compile $ do
                        regular <- isRegularFile <$> getFileStatus source
                        unless regular (throwIO InvalidSource)
                        compiler
                    withCleanup Scratch (mkdtemp (root </> ".mcmonad-build-"))
                        removeDirectoryRecursive (build ghc source binary)
                case (policy, attempt) of
                    (_, Right ()) -> at Restart (use (Just binary))
                    (AllowBundled, Left problem) | canFallback problem -> do
                        catchIOError (disableStamp (binary ++ ".proto")) (throwIO . CannotDisable problem)
                        reportBuild ("warning: " ++ show problem ++ " Using the bundled configuration.")
                    (_, Left problem) -> throwIO problem
    case outcome of
        Right () -> pure True
        Left problem -> do
            reportBuild (show (problem :: Failure) ++ " No restart was performed.")
            pure False

-- Never fall back on a publication failure or a failed build with incomplete cleanup.
canFallback :: Failure -> Bool
canFallback problem = case problem of
    MissingCompiler -> True
    InvalidSource -> True
    InvalidOutput -> True
    ProbeTimeout -> True
    WrongProtocol -> True
    Exited Compile _ -> True
    Exited Probe _ -> True
    FileProblem Compile _ -> True
    FileProblem Probe _ -> True
    Recorded cause -> canFallback cause
    NoReport cause _ -> canFallback cause
    _ -> False

-- The stable inode serializes CLI and hotkey builds, including different
-- processes. Close-on-exec releases it when Mod-q swaps the running image.
withWriter :: FilePath -> IO a -> IO a
withWriter root action = withCleanup Writer acquire hClose $ \handle -> do
    locked <- hTryLock handle ExclusiveLock
    unless locked (throwIO Busy)
    action
  where
    acquire = bracketOnError
        (Posix.openFd (root </> ".recompile.lock") Posix.ReadWrite Posix.defaultFileFlags
            { Posix.creat = Just 0o600, Posix.cloexec = True, Posix.nofollow = True })
        Posix.closeFd Posix.fdToHandle

compiler :: IO FilePath
compiler = do
    configured <- lookupEnv "MCMONAD_GHC"
    case configured of
        Just ghc | not (null ghc) ->
            if any isPathSeparator ghc then makeAbsolute ghc else pure ghc
        _ -> do
            sibling <- (</> "mcmonad-ghc") . takeDirectory <$> getExecutablePath
            installed <- doesFileExist sibling
            if installed then pure sibling else throwIO MissingCompiler

build :: FilePath -> FilePath -> FilePath -> FilePath -> IO ()
build ghc source binary stage = do
    let candidate = stage </> "mcmonad"
        report = stage </> "build.log"
        root = takeDirectory source
        modules = root </> "modules"
    outcome <- try $ do
        at Compile $ do
            hasModules <- doesDirectoryExist modules
            -- Always clear ".". On a case-insensitive filesystem mcmonad.hs
            -- would otherwise shadow the installed MCMonad module.
            let args = ["--make", source, "-i"] ++ ["-i" ++ modules | hasModules]
                    ++ ["-fforce-recomp", "-outputdir", stage, "-tmpdir", stage, "-v0", "-o", candidate]
            withBinaryFile report WriteMode $ \err ->
                withCreateProcess (child stage ghc args) { std_out = UseHandle err, std_err = UseHandle err } $
                    \_ _ _ ph -> waitForProcess ph >>= requireSuccess Compile
        at Probe $ do
            before <- identity candidate
            probe stage report candidate
            after <- identity candidate
            unless (before == after) (throwIO InvalidOutput)
        at Publish $ publish candidate binary
    case outcome of
        Right () -> pure ()
        Left failure -> do
            saved <- tryIOError $ do
                let detail = case failure of
                        FileProblem _ cause -> show failure ++ "\n" ++ show cause
                        _ -> show failure
                appendFile report ("\n" ++ detail ++ "\n")
                setFileMode report 0o600
                renameFile report (root </> "recompile.log")
            throwIO $ case saved of
                Left cause -> NoReport failure cause
                Right () -> Recorded failure
  where
    identity path = do
        st <- getSymbolicLinkStatus path
        executable <- fileAccess path False False True
        unless (isRegularFile st && linkCount st == 1 && executable) (throwIO InvalidOutput)
        pure (deviceID st, fileID st, fileSize st, modificationTimeHiRes st, statusChangeTimeHiRes st)

child :: FilePath -> FilePath -> [String] -> CreateProcess
child stage program args = (proc program args)
    { cwd = Just stage, std_in = NoStream, close_fds = True, create_group = True }

requireSuccess :: Phase -> ExitCode -> IO ()
requireSuccess _ ExitSuccess = pure ()
requireSuccess phase (ExitFailure code) = throwIO (Exited phase code)

version :: BS.ByteString
version = BS.pack (show protocolVersion)

-- Read at most one byte beyond the longest accepted answer. Require EOF
-- and successful exit as well, so a valid prefix never authorises a build.
probe :: FilePath -> FilePath -> FilePath -> IO ()
probe stage report candidate =
    withBinaryFile report AppendMode $ \err ->
        withCreateProcess (child stage candidate ["--protocol-version"])
            { std_out = CreatePipe, std_err = UseHandle err } $ \_ output _ ph -> do
                stream <- maybe (throwIO InvalidOutput) pure output
                let limit = BS.length version + 2
                finished <- timeout 5_000_000 $ do
                    answer <- BS.hGet stream limit
                    when (BS.length answer == limit) (throwIO WrongProtocol)
                    waitForProcess ph >>= requireSuccess Probe
                    unless (answer == version || answer == BS.snoc version '\n') (throwIO WrongProtocol)
                when (finished == Nothing) (throwIO ProbeTimeout)

disableStamp :: FilePath -> IO ()
disableStamp stamp = catchIOError (removeFile stamp) $ \err ->
    unless (isDoesNotExistError err) (ioError err)

-- Under the writer lock, retain a running image only when the freshly
-- probed program matches it through EOF and it is still a private file.
sameProgram :: FilePath -> FilePath -> IO Bool
sameProgram candidate binary = do
    owner <- getEffectiveUserID
    current <- tryIOError (getSymbolicLinkStatus binary)
    case current of
        Left err | not (isDoesNotExistError err) -> ioError err
        Right st | isRegularFile st, linkCount st == 1, fileOwner st == owner,
                   intersectFileModes (fileMode st) 0o7777 == ownerModes ->
            withBinaryFile candidate ReadMode $ \fresh -> bracket open hClose (equal fresh)
        _ -> pure False
  where
    open = bracketOnError
        (Posix.openFd binary Posix.ReadOnly Posix.defaultFileFlags
            { Posix.cloexec = True, Posix.nofollow = True, Posix.nonBlock = True })
        Posix.closeFd Posix.fdToHandle
    equal fresh old = do
        a <- BS.hGet fresh 65536
        b <- BS.hGet old 65536
        if a /= b then pure False
        else if BS.null a then pure True
        else equal fresh old

-- On one volume each rename is atomic. Invalidate the old permission
-- before replacing its program. No intermediate state pairs the old
-- permission with the new program, including when a rename fails.
publish :: FilePath -> FilePath -> IO ()
publish candidate binary = do
    let staged = candidate ++ ".proto"
        stamp = binary ++ ".proto"
    BS.writeFile staged (BS.snoc version '\n')
    setFileMode staged 0o600
    setFileMode candidate 0o700
    unchanged <- sameProgram candidate binary
    mask_ $ do
        unless unchanged $ do
            disableStamp stamp
            renameFile candidate binary
        renameFile staged stamp
