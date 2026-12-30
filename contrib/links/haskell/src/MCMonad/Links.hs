-- | Which browser window a link opens in.
--
-- With 'MCMonad.Config.linkBrowsers' set, mcmonad-core receives the links
-- other programs open and asks here for the window. The core knows who sent
-- a link and how to hand it over; everything about workspaces is decided
-- here. The link itself never reaches this process.
module MCMonad.Links
    ( LinkOrigin(..)
    , LinkPlan(..)
    , LinkNotice(..)
    , linkOrigin
    , senderWorkspace
    , planLink
    , linkEvent
    ) where

import Control.Applicative ((<|>))
import Data.Int (Int32)
import Data.List (elemIndex, find, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, listToMaybe)
import qualified Data.Text as T
import qualified XMonad.StackSet as W

import MCMonad.Affinity (screenForRole)
import MCMonad.Core
import MCMonad.IPC (Command(OpenLink), Event(LinkOpened), LinkNotice(..), LinkPlan(..), sendCommand)
import MCMonad.Runtime.Operations (focusWindowAnywhere, revealing)

-- | Where a link was opened from.
data LinkOrigin
    = Watched String
      -- ^ A workspace on a screen: the user is looking at it.
    | Unwatched String
      -- ^ A hidden workspace.
    | Untraced
      -- ^ The program had exited before it could be traced to a window.
    deriving (Eq, Show)

-- | The origin of a link, from the sending process and its ancestors,
-- nearest first. The nearest one with a managed window decides. One that
-- was traced but has no window anywhere in its ancestry (a menu-bar
-- program, the launcher) counts as the workspace the user is on.
linkOrigin
    :: Eq sid
    => [Int32] -> W.StackSet String l WindowRef sid sd -> LinkOrigin
linkOrigin [] _ = Untraced
linkOrigin pids ws =
    case senderWorkspace pids ws of
        Nothing  -> Watched (W.currentTag ws)
        Just tag | tag `elem` shownTags ws -> Watched tag
                 | otherwise               -> Unwatched tag

-- | Only an observed window can supply the source on a notice. A link from
-- a menu-bar app still uses the current workspace for routing (above).
senderWorkspace :: [Int32] -> W.StackSet String l WindowRef sid sd -> Maybe String
senderWorkspace pids ws =
    listToMaybe [ tag | pid <- pids, Just tag <- [home pid] ]
  where
    -- A process with windows on several workspaces is taken to be where
    -- the user is with it: in focus, else on a screen, else anywhere.
    home pid =
        let mine w = wrPid w == pid
        in  (if maybe False mine (W.peek ws) then Just (W.currentTag ws) else Nothing)
            <|> (W.tag <$> find (any mine . W.integrate' . W.stack) (orderedWorkspaces ws))

-- | Choose the window. From a workspace the user can see: the browser on
-- that workspace, else on any screen (the current one first, then by
-- role), else the one last used, which is brought up. From a hidden one:
-- the browser on that same workspace, else on the workspace the secondary
-- screen shows, else the one last used, and the view stays as it is. An
-- untraced link prefers a browser on a screen and is quiet too.
--
-- @retarget@ is false when the core cannot pick a window without taking the
-- user out of a native fullscreen Space: a quiet link then goes to the last
-- used window, wherever that is, and no window is named if none is known.
planLink
    :: Bool                             -- ^ @retarget@
    -> (WindowRef -> Maybe Int)         -- ^ place of its browser in the config
    -> Map.Map ScreenId ScreenRole
    -> Maybe WindowRef                  -- ^ the browser window last used
    -> LinkOrigin
    -> W.StackSet String l WindowRef ScreenId sd
    -> LinkPlan
planLink retarget rank roles lastUsed origin ws = case origin of
    Watched tag   -> ShowIn (on tag <|> onScreen <|> last')
    Unwatched tag -> quietly (Just tag) (on tag <|> onSecondary <|> last')
    Untraced      -> quietly Nothing (onScreen <|> last')
  where
    quietly from choice =
        let target = if retarget then choice else known
        in  QuietlyIn target (LinkNotice from (target >>= (`W.findTag` ws)))

    isBrowser = isJust . rank

    -- The nearest workspace decides, whichever browser is on it. On one
    -- workspace the browser listed first wins, then its focused window.
    on tag = find ((== tag) . W.tag) (orderedWorkspaces ws) >>= browserOf
    browserOf wsp = do
        stack <- W.stack wsp
        listToMaybe (sortOn rank (filter isBrowser (W.focus stack : W.integrate stack)))

    onScreen = listToMaybe
        [ w | scr <- W.current ws : sortOn (\s -> Map.lookup (W.screen s) roles) (W.visible ws)
            , Just w <- [browserOf (W.workspace scr)] ]
    onSecondary = do
        sid <- screenForRole roles Secondary
        tag <- W.lookupWorkspace sid ws
        on tag
    known = find (\w -> isBrowser w && W.member w ws) lastUsed
    last' = known
        <|> listToMaybe [ w | wsp <- orderedWorkspaces ws, Just w <- [browserOf wsp] ]

-- | Workspaces on a screen first, the current one before the others.
orderedWorkspaces :: W.StackSet String l a sid sd -> [W.Workspace String l a]
orderedWorkspaces ws = map W.workspace (W.current ws : W.visible ws) ++ W.hidden ws

shownTags :: W.StackSet String l a sid sd -> [String]
shownTags ws = map (W.tag . W.workspace) (W.current ws : W.visible ws)

-- | Claim a link request exactly once. Raise a foreground target before
-- handing its window number to the daemon. The URL stays in the daemon.
linkEvent :: [String] -> Event -> Maybe (M ())
linkEvent browsers (LinkOpened ident senders lastUsed retarget) = Just $ do
    ws    <- gets windowset
    roles <- gets screenRoles
    meta  <- gets windowMetadata
    let rank w = do
            app <- wmBundleId =<< Map.lookup w meta
            elemIndex (T.unpack app) browsers
        plan = planLink retarget rank roles lastUsed (linkOrigin senders ws) ws
    -- The window comes up first, so the daemon finds it in front.
    case plan of
        ShowIn (Just w) -> revealing $ focusWindowAnywhere w
        _               -> return ()
    withConnection $ \conn -> io $ sendCommand conn (OpenLink ident plan)
linkEvent _ _ = Nothing
