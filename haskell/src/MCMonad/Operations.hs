module MCMonad.Operations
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
    , attributeIgnoredWindows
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
      -- * Overlay snapshot
    , buildOverlaySnapshot
    , pushOverlaySnapshot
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
    , showWindowPicker
    , showSpotlight
      -- * Launching programs
    , spawn
      -- * Restart
    , restart
    , recompile
      -- * Timers
    , pushTimers
    , syncTimers
    , nowEpoch
      -- * Timer activity journal
    , journalStarted
    , journalSnoozed
    , journalFired
    , journalCancelled
    , journalDismissed
    , journalJumped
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

import MCMonad.Launcher
import MCMonad.Overlay
import MCMonad.Runtime.Operations
import MCMonad.System
import MCMonad.Timer
