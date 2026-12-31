module MCMonad.Main
    ( mcmonad
    , launch
    , onHiddenWorkspace
    , pairBurst
    , confirmedFocusTarget
    ) where

import Control.Applicative ((<|>))
import System.Environment (lookupEnv)

import MCMonad.Config (MConfig(..))
import MCMonad.Control.Handler (controlEvent, invalidate, newSession)
import MCMonad.Core (Layout, SnapshotPoint(..))
import MCMonad.Debug (setDebugOverlays)
import MCMonad.IPC (Command(SetLinkBrowsers, SetOcrIndex))
import MCMonad.Links (linkEvent)
import MCMonad.Menu (menuEvent, pushIndicator)
import MCMonad.Overlay (overlayEvent, pushOverlaySnapshot)
import MCMonad.Runtime (Extensions(..), confirmedFocusTarget, onHiddenWorkspace, pairBurst)
import qualified MCMonad.Runtime as Runtime
import MCMonad.Timer (pushTimers, timerEvent)

-- | Start the full desktop with a compiled user configuration.
mcmonad :: MConfig Layout -> IO ()
mcmonad = launch

launch :: MConfig Layout -> IO ()
launch cfg = do
    enabled <- (== Just "1") <$> lookupEnv "MCMONAD_WORKSPACE_CONTROL"
    session <- newSession enabled
    Runtime.launch (desktop session) cfg
  where
    desktop session = Extensions
        { configure = [SetOcrIndex (ocrIndex cfg), SetLinkBrowsers (linkBrowsers cfg)]
        , startup = pushTimers >> setDebugOverlays False
        , snapshot = publish session
        , onEvent = \e -> menuEvent e <|> overlayEvent e <|> timerEvent e
                     <|> linkEvent (linkBrowsers cfg) e <|> controlEvent session e
        }
    publish _ WindowSnapshot = pushOverlaySnapshot
    publish session Indicator = invalidate session >> pushIndicator
