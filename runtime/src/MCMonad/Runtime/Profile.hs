-- | The executables share the daemon, but each owns a separate checkpoint.
module MCMonad.Runtime.Profile (Profile(..), getConfigDir, stateFile) where

import System.Directory (getHomeDirectory)
import System.FilePath ((</>))

data Profile = Desktop | Minimal

getConfigDir :: IO FilePath
getConfigDir = (</> ".config" </> "mcmonad") <$> getHomeDirectory

stateFile :: Profile -> IO FilePath
stateFile profile = (</> name) <$> getConfigDir
  where
    name = case profile of
        Desktop -> "mcmonad.state"
        Minimal -> "minimal.state"
