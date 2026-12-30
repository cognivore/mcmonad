-- | Full desktop commands that create or replace a process.
module MCMonad.System (spawn, restart, recompile) where

import Control.Concurrent (forkIO)
import Control.Exception (catch)
import Control.Monad (unless, void, when)
import System.Directory (doesDirectoryExist, doesFileExist, removeFile)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), takeDirectory)
import System.IO.Error (isDoesNotExistError)
import System.Info (arch, os)
import System.Posix.Process (executeFile)
import System.Process (createProcess, shell, readProcessWithExitCode, CreateProcess(..))

import MCMonad.Core (M, io, logTS)
import MCMonad.IPC (protocolVersion)
import MCMonad.Runtime.Operations (getConfigDir, saveNow)

-- | Spawn an external process. The process is fully detached from the
-- window manager.
spawn :: String -> M ()
spawn cmd = io $ void $ forkIO $ void $
    createProcess (shell cmd)
        { close_fds = True
        , create_group = True
        }

-- | Path to the user's custom config source.
getConfigSource :: IO FilePath
getConfigSource = (</> "mcmonad.hs") <$> getConfigDir

-- | Path to the compiled custom binary.
getCustomBinary :: IO FilePath
getCustomBinary = (</> ("mcmonad-" ++ arch ++ "-" ++ os)) <$> getConfigDir

-- | Recompile the user's @mcmonad.hs@.  Returns 'True' on success (or if
-- no custom config exists).
--
-- Requires @$MCMONAD_GHC@ to point to a GHC that has the mcmonad library
-- in its package database.  The home-manager module and app bundle both
-- set this automatically.
recompile :: IO Bool
recompile = do
    src <- getConfigSource
    exists <- doesFileExist src
    if not exists
        then return True
        else do
            mGhc <- lookupEnv "MCMONAD_GHC"
            case mGhc of
                Nothing -> do
                    logTS $ unlines
                        [ "mcmonad: MCMONAD_GHC is not set."
                        , "  Set MCMONAD_GHC to a ghc that has the mcmonad library"
                        , "  in its package database. The home-manager module and"
                        , "  .app bundle set this automatically."
                        ]
                    return False
                Just ghc -> do
                    bin <- getCustomBinary
                    logTS $ "mcmonad: recompiling " ++ src ++ " with " ++ ghc
                    -- A config directory may carry extra modules under
                    -- modules/. The bare -i clears GHC's implicit "." so
                    -- that, on a case-insensitive filesystem, mcmonad.hs
                    -- is not taken for the MCMonad library module. Same
                    -- flags as the home-manager activation step.
                    let modulesDir = takeDirectory src </> "modules"
                    hasModules <- doesDirectoryExist modulesDir
                    let searchPath = if hasModules then ["-i", "-i" ++ modulesDir] else []
                    (exit, _, err) <- readProcessWithExitCode ghc
                        (["--make", src] ++ searchPath ++ ["-o", bin, "-v0"]) ""
                    case exit of
                        ExitSuccess -> do
                            -- Stamp the binary with the protocol version it
                            -- reports itself. The launcher reads this
                            -- sidecar and refuses a custom binary whose
                            -- stamp differs from the bundle's — that
                            -- prevents the crash-loop when the IPC has moved
                            -- on but the user's Mod-q-compiled binary
                            -- hasn't. It has to be the new binary's answer:
                            -- the library on disk can be newer than this
                            -- running process, and this process's own
                            -- version would then vouch for a binary that
                            -- speaks a different protocol.
                            (stampExit, stamp, _) <-
                                readProcessWithExitCode bin ["--protocol-version"] ""
                            case stampExit of
                                ExitSuccess -> do
                                    writeFile (bin ++ ".proto") stamp
                                    logTS "mcmonad: recompile succeeded"
                                    return True
                                _ -> do
                                    logTS "mcmonad: recompiled binary did not report a protocol version; not using it"
                                    removeFile (bin ++ ".proto") `catch` \e ->
                                        unless (isDoesNotExistError e) $
                                            logTS ("mcmonad: could not remove the old stamp: " ++ show e)
                                    return False
                        _ -> do
                            logTS $ "mcmonad: recompile FAILED:\n" ++ err
                            return False

-- | Recompile and restart the Haskell process.  The Swift daemon stays
-- running and the new process reconnects.
--
-- 1. Serialise 'WindowSet' + 'StableWindowId' state to disk
-- 2. Recompile @~\/.config\/mcmonad\/mcmonad.hs@ (if it exists)
-- 3. @exec@ the new binary (or self) with @--resume@
--
-- The @--resume@ flag is kept for backwards compatibility but is now
-- vestigial: every mcmonad startup checks for the saved state file and
-- restores from it when present, regardless of how it was launched.
restart :: M ()
restart = do
    -- 1. Serialise state
    saveNow

    -- 2. Recompile
    ok <- io recompile
    unless ok $ io $ logTS "mcmonad: recompile failed, restarting with old binary"

    -- 3. Determine which binary to exec.
    --    Use the custom binary only when its protocol-version stamp
    --    matches ours; otherwise fall back to self (the bundled
    --    binary). Without this check, a failed Mod-q recompile (or a
    --    stale binary left over from an mcmonad upgrade) would exec a
    --    binary that speaks the wrong IPC and crash-loop.
    io $ do
        customBin <- getCustomBinary
        hasCustom <- doesFileExist customBin
        customStampOk <- if hasCustom then checkProtoStamp customBin else return False
        self <- getExecutablePath
        let bin = if hasCustom && customStampOk then customBin else self
        when (hasCustom && not customStampOk) $
            logTS $
                "mcmonad: custom binary " ++ customBin
                ++ " has missing/mismatched protocol stamp; using bundled"
        logTS $ "mcmonad: exec " ++ bin ++ " --resume"
        executeFile bin False ["--resume"] Nothing
  where
    checkProtoStamp customBin = do
        let stamp = customBin ++ ".proto"
        exists <- doesFileExist stamp
        if not exists
            then return False
            else do
                contents <- readFile stamp
                case reads contents :: [(Int, String)] of
                    [(n, _)] -> return (n == protocolVersion)
                    _        -> return False
