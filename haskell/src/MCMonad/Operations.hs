-- | The operations available to a desktop configuration. Keep the
-- runtime's launch, restart and event plumbing out of user imports.
module MCMonad.Operations
    ( module MCMonad.Runtime.Operations
    , module MCMonad.Launcher
    , module MCMonad.Overlay
    , module MCMonad.System
    , module MCMonad.Timer
    ) where

import MCMonad.Launcher
import MCMonad.Overlay (attributeIgnoredWindows, buildOverlaySnapshot, pushOverlaySnapshot)
import MCMonad.Runtime.Operations hiding (revealing, saveNow, saveBeforeRestart)
import MCMonad.System (spawn, restart, recompile)
import MCMonad.Timer
    ( pushTimers, syncTimers, nowEpoch
    , journalStarted, journalSnoozed, journalFired, journalCancelled
    , journalDismissed, journalJumped
    )
