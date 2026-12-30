module MCMonad.Runtime.Operations
    ( -- * Core state transition
      windows
      -- * Viewing workspaces by learnedAffinity
    , viewWorkspace
    , focusWindowAnywhere
    , warpToFocus
    , reassertHiddenWindows
    , repairFrame
    , RepairStep(..)
    , repairStep
    , maxRepairAttempts
    , frameIsParked
    , nativeFrameOn
    , parkRetry
    , maxParkRetries
      -- * Window lifecycle
    , manage
    , manageSilent
    , restorePlacement
    , forgetPending
    , unmanage
    , replaceWindowIdentity
    , handleManagedReplacement
    , unmanagedOriginTTL
    , reclaimOriginTTL
    , reclaimOriginCap
    , pruneReclaims
    , freshReclaim
    , chooseOriginTag
    , placeManaged
    , windowsToPark
    , raiseOrder
    , stillNative
      -- * Layout messages
    , sendMessage
    , sendMessageWithNoRefresh
      -- * Window actions
    , kill
    , queryFocusedWindow
    , withFocused
    , reveal
    , setFocus
    , jumpToActiveWindow
    , revealing
    , saveNow
    , saveBeforeRestart
      -- * State persistence
    , currentSnapshot
    , saveStateIO
    , loadExtrasIO
    , keepStateCopy
    , maybeSaveState
    , loadStateIO
    , pidAlive
    , getConfigDir
    , getStateFile
      -- * Screens
    , screenWorkspace
    , rescreen
    , reassignScreens
      -- * Utilities
    , whenJust
    , findScreenForWindow
    , screenAt
    , rectOverlapArea
    , crossedScreenTag
    ) where

import Control.Monad (forM_)

import MCMonad.Kernel
    ( placeManaged, raiseOrder, replaceWindowIdentity, stillNative, windowsToPark )
import MCMonad.Kernel.Affinity (reassignScreens)
import MCMonad.Kernel.Geometry
    ( RepairStep(..), repairStep, maxRepairAttempts, parkRetry, maxParkRetries
    , frameIsParked, findScreenForWindow, rectOverlapArea, screenAt, crossedScreenTag, nativeFrameOn )
import MCMonad.Runtime.Display
import MCMonad.Runtime.Lifecycle
import MCMonad.Runtime.Navigation
import MCMonad.Runtime.StateFile

-- | Perform an action if the value is 'Just'.
whenJust :: Monad m => Maybe a -> (a -> m ()) -> m ()
whenJust = forM_
