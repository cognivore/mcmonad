-- | The shared launch sequence for both executables.
module MCMonad.Runtime
    ( launch, launchMinimal, minimalConfig, Extensions(..), noExtensions
    , onHiddenWorkspace
    , pairBurst
    , confirmedFocusTarget
    ) where

import Control.Concurrent (myThreadId)
import Control.Exception (bracket)
import Control.Monad (void, when)
import Data.IORef (newIORef)
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import System.IO (hClose)
import System.Environment (getArgs, lookupEnv)
import System.Exit (die, exitSuccess)
import System.Posix.Signals (Handler(..), installHandler, sigINT, sigTERM)

import qualified MCMonad.Runtime.Action as Action
import MCMonad.Runtime.Config
import MCMonad.Core
import MCMonad.Kernel.Focus (confirmedFocusTarget, onHiddenWorkspace)
import MCMonad.Runtime.Events (eventLoop, handleEvent, pairBurst)
import MCMonad.IPC
import MCMonad.Runtime.Display (initialLayout)
import MCMonad.Runtime.Lifecycle (manageSilent)
import MCMonad.Runtime.Profile (Profile(..))
import qualified MCMonad.Runtime.Restore as Restore
import MCMonad.Runtime.StateFile (flushSnapshot)

-- | The handshake commands precede window enumeration. Once the restored
-- layout is visible, start the extensions before running the user's hook.
-- Only events outside the window manager's protocol are offered to them.
data Extensions = Extensions
    { configure :: [Command]
    , startup :: M ()
    , snapshot :: SnapshotPoint -> M ()
    , onEvent :: Event -> Maybe (M ())
    }

noExtensions :: Extensions
noExtensions = Extensions [] (pure ()) (const (pure ())) (const Nothing)

-- | Connect to mcmonad-core and run a compiled configuration.
launch :: Extensions -> MConfig Layout -> IO ()
launch = launchWith Desktop

-- | Only the standalone tiler owns minimal.state. A desktop configuration
-- with no extensions still belongs to the desktop profile.
launchMinimal :: IO ()
launchMinimal = launchWith Minimal noExtensions minimalConfig

launchWith :: Profile -> Extensions -> MConfig Layout -> IO ()
launchWith profile extensions cfg = do
    -- A bad replacement must fail its protocol probe without contacting
    -- the daemon or touching the running configuration's saved state.
    initialize <- either (die . show) pure (Restore.prepare profile cfg)
    args <- getArgs
    when ("--protocol-version" `elem` args) $ do
        putStrLn (show protocolVersion)
        exitSuccess

    bracket connectToCore (hClose . connHandle) (runConnected profile extensions cfg initialize)

runConnected :: Profile -> Extensions -> MConfig Layout -> Restore.Initialize -> Connection -> IO ()
runConnected profile extensions cfg initialize conn = do
    reader <- newEventReader conn

    deferred1 <- awaitReady reader

    sendCommand conn QueryScreens
    (screens, deferred2) <- awaitScreens reader

    let keyMap    = mcKeys cfg cfg
        keyList   = Map.toAscList keyMap
        hotkeySpecs = zipWith (\i ((mods, kc), _) -> HotkeySpec i kc mods)
                              [0 ..] keyList
        -- Map from hotkey ID to action, for dispatch in the event loop
        hotkeyIdMap = Map.fromList
                      $ zipWith (\i (_, action) -> (i, action)) [0 ..] keyList
    sendCommand conn (RegisterHotkeys hotkeySpecs)
    mapM_ (sendCommand conn) (configure extensions)

    sendCommand conn QueryWindows
    (existingWindows, deferred3) <- awaitWindows reader

    debug <- maybe False (const True) <$> lookupEnv "MCMONAD_DEBUG"
    when debug $ logTS "mcmonad: debug logging enabled (MCMONAD_DEBUG)"

    (mst0, unmatchedLives) <- initialize screens existingWindows
    snapRef  <- newIORef Nothing
    armedRef <- newIORef False
    let mconf = withStateProfile profile $ withSnapshotHook (snapshot extensions) $ MConf
                 { connection = conn
                 , layoutDefault = T.pack (show (layoutHook cfg))
                 , latestSnapshot = snapRef
                 , saveArmed = armedRef
                 }

    let deferred = deferred1 ++ deferred2 ++ deferred3
        -- Install handlers inside the scope owning final persistence.
        -- A stop during a layout or a user hook must reach that scope.
        launchAction = do
            mainThread <- myThreadId
            let stopOnSignal = Action.requestStop mainThread
            _ <- installHandler sigTERM (Catch stopOnSignal) Nothing
            _ <- installHandler sigINT  (Catch stopOnSignal) Nothing
            void $ runM mconf mst0 $ do
                mapM_ (\wi -> manageSilent wi (manageHook cfg)) unmatchedLives
                initialLayout
                startup extensions
                userCodeDef () (startupHook cfg)
                let dispatch = handleEvent (onEvent extensions) debug cfg hotkeyIdMap
                eventLoop reader (userCodeDef () . dispatch) deferred
    Action.runUntilStopped launchAction (flushSnapshot mconf)
