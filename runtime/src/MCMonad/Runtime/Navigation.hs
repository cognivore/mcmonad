-- | Follow focus across windows, workspaces, displays and macOS Spaces.
module MCMonad.Runtime.Navigation
    ( kill, queryFocusedWindow, requestFocus, withFocused, reveal, setFocus
    , jumpToActiveWindow, revealing
    , screenWorkspace, rescreen, viewWorkspace, focusWindowAnywhere
    ) where

import Control.Monad (forM_, when)
import Control.Monad.State (get)
import qualified Data.Map.Strict as M
import Data.Time.Clock (getCurrentTime)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (Command(..), ScreenInfo, sendToCore)
import MCMonad.Kernel (visibleFocus)
import MCMonad.Kernel.Affinity (focusByRole, reassignScreens, viewByRole)
import MCMonad.Kernel.Focus (confirmedFocusTarget, onHiddenWorkspace)
import MCMonad.Runtime.Display (followScreen, placeScreens, reassertLayout, screenLayout, windows)
import qualified MCMonad.Runtime.Queries as Queries

-- | Close the actual macOS focus, including ignored windows. For a managed
-- window, first assert the next local focus so macOS cannot pull focus to
-- another workspace. Suppress the resulting front-app notification.
kill :: M ()
kill = queryFocusedWindow $ \w -> do
    ws <- gets windowset
    when (W.member w ws) $ do
        when (W.peek ws == Just w) $ do
            now <- io getCurrentTime
            modify $ \s -> s { suppressFrontAppUntil = Just (armKillChurnSuppression now) }
        shown <- gets mapped
        forM_ (visibleFocus (W.delete w ws) shown) setFocus
    sendToCore (CloseWindow (wrWindowId w) (wrPid w))

-- | Ask for native focus, including windows outside the managed set.
-- An empty answer retires the request without running the action.
queryFocusedWindow :: (WindowRef -> M ()) -> M ()
queryFocusedWindow = requestFocus Queries.Once

requestFocus :: Queries.Mode -> (WindowRef -> M ()) -> M ()
requestFocus mode action = do
    pending <- gets pendingFocusQueries
    result <- io (Queries.register mode action pending)
    case result of
        Left reason -> io $ logTS (show reason)
        Right (ticket, next) -> do
            modify $ \s -> s { pendingFocusQueries = next }
            sendToCore (QueryFocusedWindow ticket)

-- | Act on the current managed focus without an asynchronous query.
withFocused :: (WindowRef -> M ()) -> M ()
withFocused f = withWindowSet $ \ws -> forM_ (W.peek ws) f

reveal :: WindowRef -> M ()
reveal w = sendToCore (ShowWindows [w])

setFocus :: WindowRef -> M ()
setFocus w = sendToCore (FocusWindow (wrWindowId w) (wrPid w))

-- | Follow a Dock activation even when its window is on a hidden workspace.
jumpToActiveWindow :: M ()
jumpToActiveWindow = queryFocusedWindow focusWindowAnywhere

-- | Only a user action that changed focus or workspace should switch Spaces.
revealing :: M () -> M ()
revealing action = do
    let place ws = (W.currentTag ws, W.peek ws)
    before <- gets (place . windowset)
    action
    after <- gets windowset
    when (place after /= before) $ do
        target <- gets (visibleFocus after . mapped)
        sendToCore (Reveal ((\w -> (wrWindowId w, wrPid w)) <$> target))

screenWorkspace :: ScreenId -> M (Maybe String)
screenWorkspace sc = gets (W.lookupWorkspace sc . windowset)

-- | Preserve surviving screens and their workspaces before applying role
-- rules. Repeated geometry notifications must never swap monitors.
rescreen :: [ScreenInfo] -> M ()
rescreen newScreens = do
    ws <- gets windowset
    let (details, roles, summary) = screenLayout newScreens
    io (logTS summary)
    forM_ (reassignScreens details ws) $ \assigned -> do
        modify $ \s -> placeScreens $ s
            { windowset = assigned
            , screenRoles = roles
            , learnedAffinity = M.filter (`M.member` roles) (learnedAffinity s)
            }
        reassertLayout

-- | Show a workspace according to the configured view mode.
viewWorkspace :: String -> M ()
viewWorkspace = navigate . Workspace

-- | Focus a managed window, bringing its workspace on screen if necessary.
focusWindowAnywhere :: WindowRef -> M ()
focusWindowAnywhere = navigate . Window

data Destination = Workspace String | Window WindowRef

-- An explicit workspace visit may take the pointer along. Focusing a
-- window on an already visible workspace uses ordinary warp policy.
navigate :: Destination -> M ()
navigate destination = do
    s <- get
    let ws = windowset s
        affine select = select (affinityRules s) (screenRoles s) (lastOnRole s) (workspaceOrder s)
    case (workspaceViewMode s, destination) of
        -- A stale selection must stop before even a no-op layout can
        -- publish a desktop snapshot and invalidate a guarded revision.
        (_, Workspace tag) | not (W.tagMember tag ws) -> pure ()
        (_, Window w) | Nothing <- confirmedFocusTarget w ws -> pure ()
        (Classic, Workspace tag) -> windows (W.greedyView tag)
        (Classic, Window w) -> windows (W.focusWindow w)
        (Affine, Workspace tag) -> followScreen (affine viewByRole tag)
        (Affine, Window w) -> (if onHiddenWorkspace ws w then followScreen else windows) (affine focusByRole w)
