-- | Follow focus across windows, workspaces, displays and macOS Spaces.
module MCMonad.Runtime.Navigation
    ( kill, queryFocusedWindow, requestFocus, withFocused, reveal, setFocus
    , jumpToActiveWindow, revealing
    , screenWorkspace, rescreen, viewWorkspace, focusWindowAnywhere, warpToFocus
    ) where

import Control.Monad (forM_, when)
import qualified Data.Map.Strict as M
import Data.Time.Clock (getCurrentTime)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (Command(..), ScreenInfo(..), sendToCore)
import MCMonad.Kernel (visibleFocus)
import MCMonad.Kernel.Affinity (focusByRole, placeForRoles, reassignScreens, viewByRole)
import MCMonad.Runtime.Display (reassertHiddenWindows, windows)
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
jumpToActiveWindow = queryFocusedWindow $ \wr -> do
    ws <- gets windowset
    when (W.member wr ws) $ focusWindowAnywhere wr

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
    let indexed = zip [0..] newScreens
        details = [(S i, SD (siFrame si)) | (i, si) <- indexed]
        roles = M.fromList [(S i, siRole si) | (i, si) <- indexed]
    io $ logTS $ "mcmonad: screens "
        ++ unwords [show i ++ "=" ++ roleName (siRole si) | (i, si) <- indexed]
    forM_ (reassignScreens details ws) $ \assigned -> do
        modify $ \s -> s
            { windowset = case workspaceViewMode s of
                Classic -> assigned
                Affine  -> placeForRoles (affinityRules s) roles (lastOnRole s) (workspaceOrder s) assigned
            , screenRoles = roles
            , learnedAffinity = M.filter (`M.member` roles) (learnedAffinity s)
            }
        windows id
        -- A Space change can move parked windows back on screen without
        -- changing the visible set or producing a frame notification.
        reassertHiddenWindows

-- | Show a workspace according to the configured view mode.
viewWorkspace :: String -> M ()
viewWorkspace = navigate . Workspace

-- | Focus a managed window, bringing its workspace on screen if necessary.
focusWindowAnywhere :: WindowRef -> M ()
focusWindowAnywhere = navigate . Window

data Destination = Workspace String | Window WindowRef

-- In affine mode the pointer follows a workspace across displays when
-- configured. Focusing an already visible window leaves the pointer alone.
navigate :: Destination -> M ()
navigate destination = do
    mode <- gets workspaceViewMode
    case mode of
        Classic -> windows $ case destination of
            Workspace tag -> W.greedyView tag
            Window w -> W.focusWindow w
        Affine -> do
            roles <- gets screenRoles
            rules <- gets affinityRules
            lastOn <- gets lastOnRole
            order <- gets workspaceOrder
            ws <- gets windowset
            let hidden w = maybe False (`elem` map W.tag (W.hidden ws)) (W.findTag w ws)
                (follow, edit) = case destination of
                    Workspace tag -> (True, viewByRole rules roles lastOn order tag)
                    Window w -> (hidden w, focusByRole rules roles lastOn order w)
            windows edit
            now <- gets (W.screen . W.current . windowset)
            when (follow && now /= W.screen (W.current ws)) $ do
                warp <- gets warpOnSwitch
                ffm <- gets focusFollows
                when (warp || ffm) warpToFocus

-- | Put the pointer on the focused window, or in the middle of the
-- current screen when its workspace is empty.
warpToFocus :: M ()
warpToFocus = do
    ws    <- gets windowset
    rects <- gets windowRects
    let scr = W.current ws
        Rectangle sx sy sw sh = screenRect (W.screenDetail scr)
        (x, y) = case W.peek ws >>= (`M.lookup` rects) of
            Just (Rectangle rx ry rw rh) -> (rx + rw / 2, ry + rh / 2)
            Nothing                      -> (sx + sw / 2, sy + sh / 2)
    sendToCore (WarpMouse x y)
