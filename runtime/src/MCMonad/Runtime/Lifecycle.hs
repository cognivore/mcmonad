-- | Manage window identities and the placement each can recover after
-- a late enumeration, a Space transition or a destroy and recreate pair.
module MCMonad.Runtime.Lifecycle
    ( manage, manageSilent, restorePlacement, forgetPending, unmanage
    , handleManagedReplacement, tryManagedReplacement
    , unmanagedOriginTTL, chooseOriginTag
    , reclaimOriginTTL, reclaimOriginCap, pruneReclaims, freshReclaim
    ) where

import Control.Applicative ((<|>))
import Control.Exception (evaluate)
import Control.Monad (forM_, guard, unless, void, when)
import Data.Int (Int32)
import Data.List (sortBy)
import qualified Data.Map.Strict as M
import Data.Maybe (isNothing)
import Data.Monoid (Endo(..))
import Data.Ord (Down(..), comparing)
import qualified Data.Set as S
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import Data.Word (Word32)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Kernel (stackWindows, canReplace, placeManaged, replaceWindowIdentity)
import MCMonad.ManageHook (ManageHook, runManageHook)
import MCMonad.Persistence (placementOf, placePending)
import MCMonad.Runtime.Display (windows)
import MCMonad.Runtime.StateFile (maybeSaveState)
import MCMonad.Wire.Event (WindowInfo(..), metadataFromInfo, windowRef)

-- A browser can destroy its last normal window on entering native full
-- screen and recreate it hours later. Remember only that process's last
-- workspace, since surviving siblings make that inference ambiguous.
unmanagedOriginTTL :: NominalDiffTime
unmanagedOriginTTL = 4 * 3600

unmanagedOriginCap :: Int
unmanagedOriginCap = 64

-- An exact window ID can return within a few two-second reconcile sweeps.
-- Keep this interval short to limit the risk of mistaking a recycled ID.
reclaimOriginTTL :: NominalDiffTime
reclaimOriginTTL = 30

reclaimOriginCap :: Int
reclaimOriginCap = 256

-- | Ignore a replacement's old workspace if the user has since removed it.
chooseOriginTag
    :: UTCTime
    -> [String]
    -> Int32
    -> M.Map Int32 (String, UTCTime)
    -> Maybe String
chooseOriginTag now liveTags pid origins = do
    (tag, at) <- M.lookup pid origins
    guard (recent unmanagedOriginTTL now at && tag `elem` liveTags)
    return tag

-- | What was recorded of this exact window when it left management, if
-- that was recently enough to believe it is the same window back.
freshReclaim :: Ord w => UTCTime -> w -> M.Map w (a, UTCTime) -> Maybe a
freshReclaim now w reclaims = do
    (a, at) <- M.lookup w reclaims
    guard (recent reclaimOriginTTL now at)
    return a

-- | Drop expired reclaim entries and enforce the size cap (newest kept).
pruneReclaims
    :: Ord w
    => UTCTime
    -> M.Map w (a, UTCTime)
    -> M.Map w (a, UTCTime)
pruneReclaims = pruneRecent reclaimOriginTTL reclaimOriginCap

-- A clock change can put a previously recorded departure in the future.
-- It no longer supplies evidence of a recent departure.
recent :: NominalDiffTime -> UTCTime -> UTCTime -> Bool
recent ttl now at = at <= now && diffUTCTime now at <= ttl

-- Reserve one slot for this departure, even if the clocks of two
-- adjacent observations compare equal. Refreshing a key costs no slot.
remember :: Ord k => NominalDiffTime -> Int -> UTCTime -> k -> a
         -> M.Map k (a, UTCTime) -> M.Map k (a, UTCTime)
remember ttl capacity now key value =
    M.insert key (value, now) . pruneRecent ttl (capacity - 1) now . M.delete key

-- The two histories have different lifetimes and capacities. Both discard
-- expired entries before selecting the newest survivors in stable order.
pruneRecent
    :: Ord k
    => NominalDiffTime -> Int -> UTCTime
    -> M.Map k (a, UTCTime) -> M.Map k (a, UTCTime)
pruneRecent lifetime capacity now entries
    | M.size fresh <= capacity = fresh
    | otherwise = M.fromList
        . take capacity
        . sortBy (comparing (Down . snd . snd))
        . M.toList $ fresh
  where
    fresh = M.filter (\(_, at) -> recent lifetime now at) entries

-- | Route a replacement after the hook, so a first-placement rule cannot
-- undo a later workspace choice made by the user.
manage :: WindowInfo -> ManageHook -> M ()
manage = manageWith Live

-- | Batch the initial enumeration without a relayout or replacement routing.
manageSilent :: WindowInfo -> ManageHook -> M ()
manageSilent = manageWith Initial

data Arrival = Initial | Live

manageWith :: Arrival -> WindowInfo -> ManageHook -> M ()
manageWith arrival wi hook = do
    let wr = windowRef wi
    ws <- gets windowset
    unless (W.member wr ws) $ do
        -- A hook can succeed and return an Endo that throws. Demand its
        -- placement while catchM can still discard the hook's state changes.
        let place (Endo transform) = do
                origin <- replacementOrigin ws
                let placed = placeManaged wr origin transform ws
                present <- io $ evaluate (W.member wr placed)
                pure (placed, present)
        (placed, present) <- catchM (runManageHook hook wi >>= place) (place mempty)
        modify $ \s -> s
            { windowMetadata = M.insert wr (metadataFromInfo wi) (windowMetadata s) }
        -- The first snapshot must include deliberately ignored windows.
        unless present $ do
            modify $ \s -> s { ignoredWindows = S.insert wr (ignoredWindows s) }
            io $ logTS $ "IGNORED: added " ++ show wr
        case arrival of
            Initial -> modify $ \s -> s { windowset = placed }
            Live -> do
                modify $ \s -> s { unmanagedOrigin = M.delete (wiPid wi) (unmanagedOrigin s) }
                pending <- gets pendingScratchpad
                case pending of
                    Just name | present -> do
                        modify $ \s -> s
                            { scratchpads = M.insert name wr (scratchpads s), pendingScratchpad = Nothing }
                        windows (const (W.float wr (W.RationalRect 0.1 0.05 0.8 0.6) placed))
                    _ -> windows (const placed)
  where
    replacementOrigin ws = case arrival of
        Initial -> pure Nothing
        Live -> do
            now <- io getCurrentTime
            origins <- gets unmanagedOrigin
            pure (chooseOriginTag now (map W.tag (W.workspaces ws)) (wiPid wi) origins)

-- Both a live create and a suspected identity swap must consult the
-- same two histories before letting a sibling donate its placement.
historyFor :: WindowRef -> M (Maybe (PendingWindow WindowRef), Maybe Departed)
historyFor w = do
    now <- io getCurrentTime
    gets $ \s -> (M.lookup w (pendingRestore s), freshReclaim now w (reclaimOrigin s))

-- | A pending restore takes priority over an exact reclaim. Consume both
-- records on the first offer. Fall back to normal management if the
-- recorded workspace no longer exists.
restorePlacement :: WindowInfo -> M Bool
restorePlacement wi = do
    let wr = windowRef wi
    (pend, back) <- historyFor wr
    let known = fmap (\pw -> (pw, Nothing, "enumerated late; restored")) pend
            <|> fmap (\d -> (dpPlace d, dpNative d, "was still there; returned")) back
    ws <- gets windowset
    modify $ \s -> s { pendingRestore = M.delete wr (pendingRestore s)
                     , reclaimOrigin = M.delete wr (reclaimOrigin s) }
    case known of
        Just (pw, native, what)
            | not (W.member wr ws)
            , Just placed <- placePending wr pw ws -> do
                modify $ \s -> s
                    { windowMetadata = M.insert wr (metadataFromInfo wi)
                                                   (windowMetadata s)
                    , nativeFloats = maybe id (M.insert wr) native (nativeFloats s)
                    -- If it was its process's last window, it is back and
                    -- there is no replacement to route.
                    , unmanagedOrigin = maybe id (const (M.delete (wiPid wi))) back (unmanagedOrigin s)
                    }
                io $ logTS $
                    "mcmonad: window " ++ show (wiWindowId wi)
                    ++ " (pid " ++ show (wiPid wi)
                    ++ ") " ++ what ++ " to workspace " ++ pwTag pw
                windows (const placed)
                return True
        _ -> return False

-- | Stop waiting for a destroyed ID. Save any change explicitly because
-- this mutation bypasses 'windows' and pending placements are persisted.
forgetPending :: Word32 -> M ()
forgetPending wid = do
    pend <- gets pendingRestore
    let pend' = M.filterWithKey (\w _ -> wrWindowId w /= wid) pend
    unless (M.size pend' == M.size pend) $ do
        modify $ \s -> s { pendingRestore = pend' }
        maybeSaveState

-- | Remove a window from management. Called when a window is destroyed.
unmanage :: WindowRef -> M ()
unmanage w = do
    ws <- gets windowset
    -- Ignored windows still own metadata despite having no workspace.
    wasIgnored <- gets (S.member w . ignoredWindows)
    when wasIgnored $ do
        modify $ \s -> s
            { ignoredWindows = S.delete w (ignoredWindows s)
            , windowMetadata = M.delete w (windowMetadata s)
            }
        io $ logTS $ "IGNORED: removed " ++ show w ++ " (destroyed)"
    -- A placement proves membership. Capture its native geometry before deletion.
    forM_ (placementOf w ws) $ \place -> do
        now <- io getCurrentTime
        native <- gets (M.lookup w . nativeFloats)
        let !departed = Departed place native
            sibling other = other /= w && wrPid other == wrPid w
            rememberOwner
                | any sibling (stackWindows ws) = id
                | otherwise = remember unmanagedOriginTTL unmanagedOriginCap now (wrPid w) (pwTag place)
        modify $ \s -> s
            { reclaimOrigin = remember reclaimOriginTTL reclaimOriginCap now w departed (reclaimOrigin s)
            , unmanagedOrigin = rememberOwner (unmanagedOrigin s)
            , suppressFrontAppUntil = if W.peek ws == Just w
                then Just (armKillChurnSuppression now)
                else suppressFrontAppUntil s
            , sticky = S.delete w (sticky s)
            , scratchpads = M.filter (/= w) (scratchpads s)
            , windowMetadata = M.delete w (windowMetadata s)
            , parkRetries = M.delete w (parkRetries s)
            }
        -- W.delete' would leave the dead window's floating entry behind.
        windows (W.delete w)

-- | The caller paired a single destroy and create from one process.
-- Preserve the slot in one layout pass. A native float still needs its hook.
handleManagedReplacement :: WindowRef -> WindowInfo -> M ()
handleManagedReplacement old = void . tryManagedReplacement old

-- A burst is only a guess. An exact identity takes precedence, so let
-- both observations reach normal dispatch if this window already has a home.
tryManagedReplacement :: WindowRef -> WindowInfo -> M Bool
tryManagedReplacement old winfo = do
    let new = windowRef winfo
    (pend, back) <- historyFor new
    replace <- gets $ \s -> isNothing pend && isNothing back
                          && S.notMember new (ignoredWindows s)
                          && M.notMember old (nativeFloats s)
                          && canReplace (windowset s) old new
    when replace $ do
        modify $ \s -> s
            { sticky = if S.member old (sticky s)
                           then S.insert new (S.delete old (sticky s))
                           else sticky s
            , scratchpads = M.map (\w -> if w == old then new else w) (scratchpads s)
            , parkRetries = M.delete old (parkRetries s)
            , windowMetadata = M.insert new (metadataFromInfo winfo)
                                   (M.delete old (windowMetadata s))
            }
        windows (replaceWindowIdentity old new)
    pure replace
