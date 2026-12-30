-- | Full desktop commands that create or replace a process.
module MCMonad.System (spawn, restart, recompile, recompileOrFallback) where

import Control.Concurrent (forkIO)
import Control.Monad (void)
import System.Environment (getExecutablePath)
import System.Posix.Process (executeFile)
import System.Process (CreateProcess(..), createProcess, shell)

import MCMonad.Core (M, io)
import MCMonad.Runtime.Operations (saveBeforeRestart)
import MCMonad.System.Compiler (recompileOrFallback, withRecompiled)

-- | Spawn an external process. The process is fully detached from the
-- window manager.
spawn :: String -> M ()
spawn cmd = io $ void $ forkIO $ void $
    createProcess (shell cmd)
        { close_fds = True
        , create_group = True
        }

-- | Build and check the user's configuration. Without a source there
-- is nothing to change. Both the CLI and Mod-q use this same transaction.
recompile :: IO Bool
recompile = withRecompiled (const (pure ()))

-- | Keep the current process running on a failed build. A successful
-- restart uses exactly the binary we just checked, or self with no source.
restart :: M ()
restart = do
    saveBeforeRestart
    io $ void $ withRecompiled $ \compiled -> do
        program <- maybe getExecutablePath pure compiled
        executeFile program False ["--resume"] Nothing
