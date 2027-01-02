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
import Data.Foldable (asum, minimumBy)
import Data.Int (Int32)
import Data.List (elemIndex, find, sortOn)
import qualified Data.Map.Strict as Map
import Data.List.NonEmpty (nonEmpty)
import Data.Maybe (isJust)
import Data.Ord (comparing)
import qualified Data.Text as T
import qualified XMonad.StackSet as W

import MCMonad.Affinity (screenForRole)
import MCMonad.Core
import MCMonad.IPC (Command(OpenLink), Event(LinkOpened), LinkNotice(..), LinkPlan(..), sendToCore)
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
        Just tag | any ((== tag) . W.tag . W.workspace) (W.screens ws) -> Watched tag
                 | otherwise -> Unwatched tag

-- | Only an observed window can supply the source on a notice. A link from
-- a menu-bar app still uses the current workspace for routing (above).
senderWorkspace :: [Int32] -> W.StackSet String l WindowRef sid sd -> Maybe String
senderWorkspace pids ws = asum (map home pids)
  where
    -- W.workspaces already visits the current workspace first, then
    -- the other screens, then the hidden workspaces.
    home pid = W.tag <$> find (any ((== pid) . wrPid) . W.integrate' . W.stack) (W.workspaces ws)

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

    -- The nearest workspace decides, whichever browser is on it. On one
    -- workspace the browser listed first wins, then its focused window.
    on tag = find ((== tag) . W.tag) (W.workspaces ws) >>= browserOf
    browserOf wsp = do
        W.Stack focused up down <- W.stack wsp
        choices <- nonEmpty [(i,w) | w <- focused : reverse up ++ down, Just i <- [rank w]]
        pure (snd (minimumBy (comparing fst) choices))

    onScreen = asum (map (browserOf . W.workspace) screens)
    screens = W.current ws : sortOn (\s -> Map.lookup (W.screen s) roles) (W.visible ws)
    onSecondary = do
        sid <- screenForRole roles Secondary
        tag <- W.lookupWorkspace sid ws
        on tag
    known = find (\w -> isJust (rank w) && W.member w ws) lastUsed
    last' = known <|> asum (map browserOf (W.workspaces ws))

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
    sendToCore (OpenLink ident plan)
linkEvent _ _ = Nothing
