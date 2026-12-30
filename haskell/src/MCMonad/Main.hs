module MCMonad.Main
    ( mcmonad
    , launch
    , onHiddenWorkspace
    , pairBurst
    , confirmedFocusTarget
    ) where

import Control.Applicative ((<|>))

import MCMonad.Config (MConfig(..))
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
launch cfg = Runtime.launch desktop cfg
  where
    desktop = Extensions
        { configure = [SetOcrIndex (ocrIndex cfg), SetLinkBrowsers (linkBrowsers cfg)]
        , startup = pushTimers >> setDebugOverlays False
        , snapshot = publish
        , onEvent = \e -> menuEvent e <|> overlayEvent e <|> timerEvent e
                     <|> linkEvent (linkBrowsers cfg) e
        }
    publish WindowSnapshot = pushOverlaySnapshot
    publish Indicator = pushIndicator
