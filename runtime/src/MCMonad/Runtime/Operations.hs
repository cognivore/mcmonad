-- | Operations available to the runtime and desktop extensions.
-- Re-export each family from the module that owns its implementation.
-- The launch loop alone owns initial layout and profile selection.
module MCMonad.Runtime.Operations
    ( module MCMonad.Runtime.Display
    , module MCMonad.Runtime.Lifecycle
    , module MCMonad.Runtime.Navigation
    , module MCMonad.Runtime.StateFile
    , module MCMonad.Kernel
    , module MCMonad.Kernel.Affinity
    , module MCMonad.Kernel.Geometry
    , whenJust
    ) where

import Control.Monad (forM_)

import MCMonad.Kernel
    ( placeManaged, raiseOrder, replaceWindowIdentity, stillNative, windowsToPark )
import MCMonad.Kernel.Affinity (reassignScreens)
import MCMonad.Kernel.Geometry
    ( RepairStep(..), repairStep, maxRepairAttempts, parkRetry, maxParkRetries
    , frameIsParked, findScreenForWindow, rectOverlapArea, screenAt, crossedScreenTag, nativeFrameOn )
import MCMonad.Runtime.Display
    ( windows, warpToFocus, reassertHiddenWindows, repairFrame, sendMessage, sendMessageWithNoRefresh )
import MCMonad.Runtime.Lifecycle hiding (tryManagedReplacement)
import MCMonad.Runtime.Navigation hiding (requestFocus)
import MCMonad.Runtime.StateFile
    ( maybeSaveState, saveNow, saveBeforeRestart, currentSnapshot, saveStateIO
    , loadStateIO, loadExtrasIO, keepStateCopy, getConfigDir, getStateFile, pidAlive )

-- | Perform an action if the value is 'Just'.
whenJust :: Monad m => Maybe a -> (a -> m ()) -> m ()
whenJust = forM_
