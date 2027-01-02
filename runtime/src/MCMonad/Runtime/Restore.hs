-- | Validate a compiled configuration before advertising its protocol.
-- Only the returned action can read saved state, once the core has replied.
module MCMonad.Runtime.Restore (prepare, Initialize) where

import Control.Exception (evaluate)
import Control.Monad (filterM, unless, when)
import Data.List (partition)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import qualified Data.Set as Set
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.Kernel (stackWindows)
import MCMonad.Kernel.Geometry (absoluteFrame, validFrame)
import MCMonad.Kernel.Affinity (placeForRoles)
import MCMonad.Persistence
    ( SerialState(..), persistenceVersion, serialToWindowSet, partitionPending
    , StateExtras(..), noExtras, pruneExtras, restoreLayoutsWith )
import qualified MCMonad.Runtime.Action as Action
import MCMonad.Runtime.Config (MConfig(..))
import MCMonad.Runtime.Profile (Profile)
import qualified MCMonad.Runtime.Queries as Queries
import MCMonad.Wire.Event (ScreenInfo(..), WindowInfo, metadataFromInfo, windowRef)
import MCMonad.Runtime.StateFile (keepStateCopyFor, loadExtrasFor, loadStateFor, pidAlive)

type Initialize = [ScreenInfo] -> [WindowInfo] -> IO (MState, [WindowInfo])

data InvalidConfig = NoWorkspaces | EmptyTag | DuplicateTag

instance Show InvalidConfig where
    show problem = "Cannot start McMonad. " ++ reason
        ++ " No connection or save was attempted. Fix mcWorkspaces and recompile."
      where
        reason = case problem of
            NoWorkspaces -> "At least one workspace is required."
            EmptyTag -> "Each workspace needs a nonempty tag."
            DuplicateTag -> "Each workspace needs a unique tag."

prepare :: Profile -> MConfig Layout -> Either InvalidConfig Initialize
prepare profile cfg = case tags of
    [] -> Left NoWorkspaces
    first:_
        | any null tags -> Left EmptyTag
        | Set.size known /= length tags -> Left DuplicateTag
        | otherwise -> Right (initialize first)
  where
    tags = mcWorkspaces cfg
    known = Set.fromList tags

    initialize first screens live = do
        let indexed = zip [0..] screens
            geometry = [(S i, SD (siFrame si)) | (i, si) <- indexed]
            roles = Map.fromList [(S i, siRole si) | (i, si) <- indexed]
            -- The same assignment algorithm handles first run and restore.
            -- Fresh workspaces occupy the available screens in config order.
            fresh = SerialState
                { ssVersion = persistenceVersion, ssStacks = [], ssCurrentTag = first
                , ssFloating = [], ssAffinity = zip tags (map fst indexed)
                , ssTimers = [], ssNextTimerId = 1
                }
        checkpoint <- loadStateFor profile
        (saved, extras) <- case checkpoint of
            Nothing -> pure (fresh, noExtras)
            Just raw -> compatible profile known raw

        let layout = layoutHook cfg
            loaded = serialToWindowSet layout tags geometry saved
            -- A finite fraction can overflow on a different monitor. Even
            -- hidden and pending windows can move to any attached display.
            fits rect = all (validFrame . flip absoluteFrame rect . snd) geometry
            floats = Map.filter fits (W.floating loaded)
        desktop <- restoreLayoutsWith admitLayout layout (seLayouts extras) loaded { W.floating = floats }
        let metadata = Map.fromList [(windowRef wi, metadataFromInfo wi) | wi <- live]
            (confirmed, absent) = partitionPending (Map.keysSet metadata) desktop
            restored = Set.fromList (stackWindows confirmed)
            unmatched = filter ((`Set.notMember` restored) . windowRef) live
        -- An empty enumeration can mean display sleep. Keep every missing
        -- placement until its process is gone, probing each PID only once.
        let omitted = Map.size (W.floating loaded) - Map.size floats
        when (omitted > 0) $ logTS $ "mcmonad: kept the workspace but dropped " ++ show omitted
            ++ " floating frame(s) that overflow on an attached display. The original state is in .prev."
        let owners = Set.map wrPid (Map.keysSet absent)
        alive <- Set.fromList <$> filterM pidAlive (Set.toList owners)
        let pending = Map.filterWithKey (\w _ -> Set.member (wrPid w) alive) absent
            retained = pruneExtras known (Set.union restored (Map.keysSet pending)) extras
            visible = Map.fromList [(tag, S sid) | (tag, sid) <- ssAffinity saved]
            placed = case viewMode cfg of
                Affine  -> placeForRoles (affinity cfg) roles Map.empty tags confirmed
                Classic -> confirmed

        when (isJust checkpoint) $ do
            logTS $ "mcmonad: restored " ++ show (Set.size restored)
                ++ " window(s); " ++ show (Map.size pending) ++ " pending (saved, not enumerated yet); "
                ++ show (Map.size absent - Map.size pending) ++ " dead (process gone); "
                ++ show (length unmatched) ++ " new"
            when (Set.null restored && not (Map.null pending)) $
                logTS "mcmonad: the daemon enumerated none of the saved windows; holding every placement until they are reported"
        let mode = case viewMode cfg of Affine -> " (affine)"; Classic -> " (classic)"
        logTS $ "mcmonad: screens "
            ++ unwords [show i ++ "=" ++ roleName (siRole si) | (i, si) <- indexed] ++ mode

        queries <- Queries.new
        let state = MState
                { windowset = placed
                , mapped = Set.empty
                , learnedAffinity = Map.union visible (seLearnedAffinity retained)
                , inputMode = "default"
                , sticky = Set.empty
                , scratchpads = Map.empty
                , scratchpadRects = Map.empty
                , pendingScratchpad = Nothing
                , windowRects = Map.empty
                , warpOnSwitch = mouseWarping cfg
                , focusFollows = focusFollowsMouse cfg
                , affinityRules = affinity cfg
                , workspaceViewMode = viewMode cfg
                , workspaceOrder = tags
                , screenRoles = roles
                , lastOnRole = Map.empty
                , windowMetadata = metadata
                , debugOverlays = False
                , ignoredWindows = Set.empty
                , frameRepairs = Map.empty
                , parkRetries = Map.empty
                , nativeFloats = seNativeFloats retained
                , movingNatives = Set.empty
                , lastSaveAt = Nothing
                , timers = ssTimers saved
                , nextTimerId = ssNextTimerId saved
                , focusIntent = Nothing
                , pendingFocusQueries = queries
                , pendingWorkspaceFocus = Nothing
                , focusEpoch = 0
                , suppressFrontAppUntil = Nothing
                , emptyWorkspaceGuardUntil = Nothing
                , unmanagedOrigin = Map.empty
                , reclaimOrigin = Map.empty
                , pendingRestore = pending
                }
        pure (state, unmatched)

-- A layout can parse successfully but throw on its first save, even
-- inside a currently inactive branch. Keep the configured default then.
admitLayout :: Maybe (Layout WindowRef) -> IO (Maybe (Layout WindowRef))
admitLayout candidate = Action.orElse (evaluate (candidate >>= forceLayout)) $
    Nothing <$ logTS "mcmonad: cannot read or save a workspace layout. Using its configured default."
  where
    forceLayout layout@(Layout l) = l `seq` foldr seq () (show l) `seq` Just layout

-- Save a recovery copy before a config change can discard window placement.
-- An intentional rename and a mistaken fallback config look identical here.
compatible :: Profile -> Set.Set String -> SerialState WindowRef
           -> IO (SerialState WindowRef, StateExtras)
compatible profile tags raw = do
    extras <- loadExtrasFor profile
    let known = (`Set.member` tags) . fst
        (kept, removed) = partition known (ssStacks raw)
        lost = length (filter (isJust . snd) removed)
        current = case kept of
            (tag,_):_ | Set.notMember (ssCurrentTag raw) tags -> tag
            _ -> ssCurrentTag raw
    unless (lost == 0) $ do
        logTS $ "mcmonad: WARNING: the saved state has windows on " ++ show lost
            ++ " workspace(s) this config does not define; their windows will be placed as new"
        keepStateCopyFor profile ".unknown-workspaces"
    pure (raw { ssStacks = kept, ssCurrentTag = current
              , ssAffinity = filter known (ssAffinity raw) }, extras)
