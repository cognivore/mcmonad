{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

module MCMonad.Core
    ( -- * The M monad
      M(..), MState(..)
    , MConf(MConf, connection, layoutDefault, latestSnapshot, saveArmed)
    , withStateProfile, stateProfile
    , SnapshotPoint(..), withSnapshotHook, notifySnapshot
    , runM, catchM, userCode, userCodeDef
    , io, withConnection, withWindowSet
      -- * Re-exports for convenience
    , gets, modify, asks, MonadIO(..)
      -- * Logging
    , logTS
      -- * Window and screen types
    , WindowRef(..), ScreenId(..), ScreenDetail(..)
      -- * Screen roles and affinity rules (see "MCMonad.Affinity")
    , ScreenRole(..), roleName, parseRole
    , AffinityRule(..), ViewMode(..)
    , WindowSet, WindowSpace
      -- * Window metadata cache
    , WindowMetadata(..)
      -- * Timers
    , Timer(..)
      -- * Lazy restore
    , PendingWindow(..)
    , Departed(..)
      -- * Persisted-state snapshot
    , StateSnapshot(..)
      -- * Layout system
    , Layout(..)
    , LayoutClass(..)
    , SomeMessage, Message, fromMessage, someMessage
      -- * Layout messages (re-exported from xmonad)
    , Resize, IncMasterN, ChangeLayout
      -- * Geometry
    , Rectangle(..)
    , FrameRepair(..)
    , ParkRetries(..)
      -- * IPC connection (opaque)
    , Connection(..)
      -- * Affinity
    , updateAffinities
    , visibleAffinities
      -- * Focus resolution
    , resolveFocusedWindow
    , visibleScreenWindows
      -- * Focus authority
    , FocusIntent(..), WorkspaceFocusCheck(..)
    , armingIntent
    , isFocusIntentTarget
    , armKillChurnSuppression
    , armEmptyWorkspaceGuard
    , shouldSuppressFrontApp
    , isIntentTargetPid
    , isSettlingEcho
    , isSettlingPidEcho
    , withinSettleWindow
    ) where

import Control.Concurrent.MVar
import Control.Monad (guard)
import Control.Monad.Reader
import Control.Monad.State.Strict
import Data.IORef (IORef)
import Data.Int (Int32)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import Data.Text (Text)
import Data.Time.Clock (UTCTime)
import Data.Time.Format (formatTime, defaultTimeLocale)
import Data.Time.LocalTime (getZonedTime)
import Data.Typeable (Typeable)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic)
import System.IO (Handle, hPutStrLn, stderr)
import Text.Read (Lexeme(..), Read(..), ReadPrec, lexP, parens, (+++))
import qualified XMonad.Core as XMonad
import qualified XMonad.Layout as XMonad (Resize(..), IncMasterN(..), ChangeLayout(..))
import qualified XMonad.StackSet as W

import MCMonad.Kernel.Types
import MCMonad.Kernel.Affinity
    ( ScreenRole(..), roleName, parseRole, AffinityRule(..), ViewMode(..)
    , updateAffinities, visibleAffinities )
import MCMonad.Kernel.Focus
import MCMonad.Kernel.Geometry (FrameRepair(..), ParkRetries(..))
import qualified MCMonad.Runtime.Action as Action
import MCMonad.Runtime.Profile (Profile(..))
import MCMonad.Wire.Instances ()

-- ---------------------------------------------------------------------------
-- Logging

-- | Write a line to stderr prefixed with a millisecond timestamp. A
-- drop-in replacement for @hPutStrLn stderr@ so log lines can be
-- correlated with how much time actually passed between them, not just
-- their relative order. Uses local time (not UTC) so these timestamps
-- line up with mcmonad-core's, which are local via Swift's DateFormatter.
logTS :: String -> IO ()
logTS msg = do
    t <- getZonedTime
    hPutStrLn stderr (formatTime defaultTimeLocale "%H:%M:%S%3Q " t ++ msg)

-- | Cached subset of 'MCMonad.IPC.WindowInfo' kept per managed window,
-- so 'MCMonad.Operations.windows' can build snapshots without making
-- the daemon re-query AX for every layout pass. Updated by the
-- 'WindowCreated' event handler and torn down by 'WindowDestroyed'.
data WindowMetadata = WindowMetadata
    { wmAppName  :: !(Maybe Text)
    , wmTitle    :: !(Maybe Text)
    , wmBundleId :: !(Maybe Text)
    , wmSubrole  :: !(Maybe Text)
    } deriving (Eq, Show, Read, Generic)

-- ---------------------------------------------------------------------------
-- Timers
--
-- A countdown reminder owned by the Haskell brain (not the Swift daemon).
-- The brain is the source of truth: it assigns ids, stamps the origin
-- workspace, persists the list across Mod-q\/launchd restarts, and tells
-- mcmonad-core what to render. The daemon keeps the wall clock (a 1-second
-- tick) and the UI (menubar countdown + reminder HUD); when a timer's
-- 'tmFireAt' passes it fires a reminder and reports the fire back so the
-- brain drops it from state. See 'MCMonad.Operations.pushTimers' and the
-- timer event handlers in "MCMonad.Main".

-- | One running countdown timer.
data Timer = Timer
    { tmId        :: !Int
      -- ^ Monotonic id assigned by the brain ('MCMonad.Core.nextTimerId').
      -- Never reused, so the daemon's fired-id guard can't collide.
    , tmLabel     :: !String
      -- ^ User-authored reminder text, shown in the menubar dropdown and
      -- the \"time's up\" HUD. This is deliberate display text (not a
      -- sniffed window title), so it is persisted verbatim.
    , tmFireAt    :: !Double
      -- ^ Absolute fire time as POSIX epoch seconds (UTC), matching the
      -- daemon's @Date().timeIntervalSince1970@. Absolute (not a
      -- remaining-duration) so a timer fires at the right wall-clock
      -- moment regardless of how long a restart took.
    , tmWorkspace :: !String
      -- ^ Tag of the workspace that was current when the timer was
      -- started. Drives the reminder HUD's \"Jump to workspace\" button.
    , tmDurationSec :: !(Maybe Double)
      -- ^ The interval that produced this reminder, reused by Peek.
      -- Older saved timers have no recorded duration.
    } deriving (Eq, Show, Generic)

-- Accept the old four-field record too: adding Peek must not discard a
-- saved WindowSet just because it contains a timer from before this field.
instance Read Timer where
    readPrec = parens $ do
        Ident "Timer" <- lexP
        Punc "{" <- lexP
        tid <- field "tmId"
        Punc "," <- lexP
        label <- field "tmLabel"
        Punc "," <- lexP
        fireAt <- field "tmFireAt"
        Punc "," <- lexP
        workspace <- field "tmWorkspace"
        duration <- (do Punc "," <- lexP
                        field "tmDurationSec") +++ pure Nothing
        Punc "}" <- lexP
        pure (Timer tid label fireAt workspace duration)
      where
        field :: Read a => String -> ReadPrec a
        field name = do
            Ident actual <- lexP
            guard (actual == name)
            Punc "=" <- lexP
            readPrec

-- ---------------------------------------------------------------------------
-- Lazy restore
--
-- A window recorded in the saved snapshot that mcmonad-core has not
-- confirmed alive. Absence from one enumeration is not death: on
-- 2026-08-28 a daemon restart while the display was asleep produced an
-- empty first enumeration, every saved window was declared stale and
-- deleted, the emptied snapshot was written straight back to disk, and
-- the very same windows were re-adopted as brand-new ones onto the
-- current workspace two seconds later. Every workspace assignment was
-- lost in one write.
--
-- Pending windows live outside the live 'WindowSet' — they are never
-- laid out, focused or parked as ghosts — but carry enough context to
-- go back exactly where they were the moment the daemon reports them.
-- See 'MCMonad.Persistence.partitionPending' / 'placePending'.

-- | Where a saved-but-unconfirmed window belongs.
data PendingWindow a = PendingWindow
    { pwTag     :: !String
      -- ^ Workspace it was saved on.
    , pwBefore  :: ![a]
      -- ^ The windows that preceded it on that workspace in display
      -- order at save time, nearest first. When it returns it is
      -- re-inserted right after the nearest of these that is present,
      -- or at the top if none is — so any subset of a workspace's
      -- windows, returning in any order, reassembles in the saved
      -- order.
    , pwFocused :: !Bool
      -- ^ It held that workspace's focus at save time; it takes the
      -- focus back when it returns.
    , pwFloat   :: !(Maybe (Rational, Rational, Rational, Rational))
      -- ^ Its floating rectangle (x, y, w, h), if it was floating.
    } deriving (Eq, Show)

-- | Where a window was when it left management, so that it can go back
-- there if it turns out not to have died ('MState.reclaimOrigin').
data Departed = Departed
    { dpPlace  :: !(PendingWindow WindowRef)
    , dpNative :: !(Maybe Rectangle)
      -- ^ Its own frame, if it was one of 'MState.nativeFloats'.
    } deriving (Eq, Show)

-- ---------------------------------------------------------------------------
-- Persisted-state snapshot

-- | Everything 'MCMonad.Operations.saveStateIO' writes, gathered from
-- 'MState' in one place so that every save site — the throttled save
-- in 'MCMonad.Operations.windows', timer edits, Mod-q, and the
-- exit-time flush — serialises exactly the same thing. The latest one
-- is mirrored into 'latestSnapshot' so it can be written from outside
-- the 'M' monad when the process is told to stop.
data StateSnapshot = StateSnapshot
    { snWindowSet   :: !WindowSet
    , snLayoutDefault :: !Text
    , snAffinity    :: !(Map.Map String ScreenId)
      -- ^ The workspace each attached screen shows. Restore reads it as
      -- "this screen had this workspace", so it holds visible workspaces only.
    , snLearned     :: !(Map.Map String ScreenId)
      -- ^ 'MState.learnedAffinity': the screen every workspace was last
      -- shown on, hidden ones included. Saved beside the state file (see
      -- 'MCMonad.Persistence.StateExtras').
    , snNativeFloats :: !(Map.Map WindowRef Rectangle)
      -- ^ 'MState.nativeFloats'. Saved beside the state file.
    , snTimers      :: ![Timer]
    , snNextTimerId :: !Int
    , snPending     :: !(Map.Map WindowRef (PendingWindow WindowRef))
      -- ^ Folded back into their workspaces on save, so the file always
      -- records where every window belongs, confirmed or not.
    }

-- ---------------------------------------------------------------------------
-- Message system

-- | Message system: reuse xmonad's directly so xmonad-contrib layouts work.
type Message = XMonad.Message
type SomeMessage = XMonad.SomeMessage
type Resize = XMonad.Resize
type IncMasterN = XMonad.IncMasterN
type ChangeLayout = XMonad.ChangeLayout

fromMessage :: XMonad.Message a => SomeMessage -> Maybe a
fromMessage = XMonad.fromMessage

someMessage :: XMonad.Message a => a -> SomeMessage
someMessage = XMonad.SomeMessage

-- ---------------------------------------------------------------------------
-- Layout system

-- | The layout typeclass. Mirrors xmonad's LayoutClass but uses 'M' instead of 'X'.
class (Show (layout a), Typeable layout) => LayoutClass layout a where

    -- | Read saved state with the concrete layout from the user's config
    -- as a witness. Combinators pass the witness down to boxed children.
    layoutReadPrec :: Read (layout a) => layout a -> ReadPrec (layout a)
    layoutReadPrec _ = readPrec

    -- | Run the layout on a workspace. Default delegates to 'doLayout' or
    -- 'emptyLayout' depending on whether the stack is empty.
    runLayout :: W.Workspace String (layout a) a -> Rectangle
              -> M ([(a, Rectangle)], Maybe (layout a))
    runLayout (W.Workspace _ l s) r = maybe (emptyLayout l r) (doLayout l r) s

    -- | Lay out windows given a stack. Default wraps 'pureLayout'.
    doLayout :: layout a -> Rectangle -> W.Stack a
             -> M ([(a, Rectangle)], Maybe (layout a))
    doLayout l r s = return (pureLayout l r s, Nothing)

    -- | Pure version of layout. Default gives every window the full rectangle.
    pureLayout :: layout a -> Rectangle -> W.Stack a -> [(a, Rectangle)]
    pureLayout _ r s = [(W.focus s, r)]

    -- | Handle the case when the workspace is empty. Default returns no windows.
    emptyLayout :: layout a -> Rectangle
                -> M ([(a, Rectangle)], Maybe (layout a))
    emptyLayout _ _ = return ([], Nothing)

    -- | Handle a message. Default wraps 'pureMessage'.
    handleMessage :: layout a -> SomeMessage -> M (Maybe (layout a))
    handleMessage l m = return (pureMessage l m)

    -- | Pure version of message handling. Default ignores all messages.
    pureMessage :: layout a -> SomeMessage -> Maybe (layout a)
    pureMessage _ _ = Nothing

    -- | Human-readable description of the layout.
    description :: layout a -> String
    description = show

-- | Existential wrapper for layouts, allowing different layout types to be
-- stored in the same StackSet.
data Layout a = forall l. (LayoutClass l a, Read (l a)) => Layout (l a)

instance Show (Layout a) where
    showsPrec p (Layout l) = showsPrec p l

instance LayoutClass Layout WindowRef where
    layoutReadPrec (Layout l) = Layout <$> layoutReadPrec l
    runLayout (W.Workspace tag (Layout l) s) r =
        fmap (fmap (fmap Layout)) $ runLayout (W.Workspace tag l s) r
    doLayout (Layout l) r s = fmap (fmap (fmap Layout)) $ doLayout l r s
    pureLayout (Layout l) = pureLayout l
    emptyLayout (Layout l) r = fmap (fmap (fmap Layout)) $ emptyLayout l r
    handleMessage (Layout l) m = fmap (fmap Layout) $ handleMessage l m
    pureMessage (Layout l) m = Layout <$> pureMessage l m
    description (Layout l) = description l

-- Only the user's config supplies the concrete type needed by layoutReadPrec.
instance Read (Layout a) where
    readsPrec _ _ = []

-- ---------------------------------------------------------------------------
-- The WindowSet — xmonad's StackSet instantiated with our types

-- | The complete window manager state: all workspaces, screens, and windows.
type WindowSet = Desktop (Layout WindowRef)

-- | A single workspace.
type WindowSpace = W.Workspace String (Layout WindowRef) WindowRef

-- ---------------------------------------------------------------------------
-- IPC connection

-- | A connection to the mcmonad-core Swift daemon over a Unix socket.
data Connection = Connection
    { connHandle :: !Handle
    , connLock   :: !(MVar ())
    }

-- ---------------------------------------------------------------------------
-- The M monad

-- | A native focus change that would leave the current workspace.
-- Give destruction of the departing window time to arrive before asking
-- the daemon whether this exact candidate still has focus.
data WorkspaceFocusCheck = WorkspaceFocusCheck
    { checkTarget :: !WindowRef
    , checkAfterNS :: !Word64  -- monotonic nanoseconds
    }

-- | Mutable window manager state.
data MState = MState
    { windowset         :: !WindowSet
    , mapped            :: !(Set WindowRef)
    , learnedAffinity   :: !(Map.Map String ScreenId)
    , inputMode         :: !String
      -- ^ Current input mode (\"default\", \"resize\", etc.).
    , sticky            :: !(Set WindowRef)
      -- ^ Windows that follow focus across workspace switches.
    , scratchpads       :: !(Map.Map String WindowRef)
      -- ^ Named scratchpad windows (name -> window ref).
    , scratchpadRects   :: !(Map.Map String W.RationalRect)
      -- ^ Last known geometry of each scratchpad, saved on hide so it
      -- can be restored on the next show (preserves user resizes).
    , pendingScratchpad :: !(Maybe String)
      -- ^ When set, the next window created is registered as this scratchpad.
    , windowRects      :: !(Map.Map WindowRef Rectangle)
      -- ^ Last known positions of all visible windows (from the most recent
      -- layout pass). Used for directional focus navigation.
    , warpOnSwitch     :: !Bool
      -- ^ Whether to warp the mouse cursor to the focused window on
      -- workspace\/screen changes. Set from config at startup.
    , focusFollows     :: !Bool
      -- ^ 'MCMonad.Config.focusFollowsMouse'; an affinity view that moves
      -- focus across screens takes the pointer along when this is on, or
      -- the next mouse move would hand focus straight back.
    , affinityRules    :: ![AffinityRule]
      -- ^ 'MCMonad.Config.affinity'.
    , workspaceViewMode :: !ViewMode
      -- ^ 'MCMonad.Config.viewMode'.
    , workspaceOrder   :: ![String]
      -- ^ 'MCMonad.Config.mcWorkspaces': the tie-break order when a
      -- screen needs a workspace of its role.
    , screenRoles      :: !(Map.Map ScreenId ScreenRole)
      -- ^ Role of every attached screen, from the latest 'ScreensChanged'.
    , lastOnRole       :: !(Map.Map ScreenRole String)
      -- ^ The workspace each role's screen showed most recently, so a
      -- screen that goes away and comes back gets its workspace back.
    , windowMetadata   :: !(Map.Map WindowRef WindowMetadata)
      -- ^ Cached app/title/bundle metadata for every managed window.
      -- Populated by 'WindowCreated' (and the startup window-enumeration
      -- path), torn down by 'WindowDestroyed'. Used by 'windows' to
      -- build the OverlaySnapshot that drives the menubar workspace
      -- tree and the debug overlay. Without this cache the snapshot
      -- could only carry @(wid, pid)@; 'WindowInfo' is discarded by
      -- 'manage' after the manage hook runs.
    , debugOverlays    :: !Bool
      -- ^ Whether to draw debug frame overlays. Off by default. Toggled
      -- by 'MCMonad.Debug.toggleDebugOverlays' (either from xmonad.hs
      -- or the menubar's "Debug frame overlays" item).
    , frameRepairs     :: !(Map.Map Word32 FrameRepair)
      -- ^ Windows the brain is watching for a size repair, keyed by
      -- window id. Filled by 'MCMonad.IPC.WindowFrameDefied' readbacks,
      -- re-checked on later frame changes, cleared on the next layout
      -- decision for the window and on destroy.
    , parkRetries      :: !(Map.Map WindowRef ParkRetries)
      -- ^ Hidden windows that reported themselves on screen and were parked
      -- again for it. Bounds how often that is done
      -- ('MCMonad.Operations.parkRetry').
    , ignoredWindows   :: !(Set WindowRef)
      -- ^ Windows the manage hook explicitly 'MCMonad.ManageHook.doIgnore'd:
      -- present in 'windowMetadata' but deliberately absent from
      -- 'windowset', since mcmonad never positions or tracks them.
      -- Tracked separately so a query for "what's on this screen" (e.g.
      -- a window switcher's per-screen filter) can still attribute them
      -- to whichever screen they physically sit on — mcmonad-core
      -- resolves their live AX frame on demand, since this state only
      -- ever carries identity. Added in 'MCMonad.Operations.manage' \/
      -- 'manageSilent' when the post-hook 'windowset' doesn't contain the
      -- window; removed in 'MCMonad.Operations.unmanage'.
    , nativeFloats     :: !(Map.Map WindowRef Rectangle)
      -- ^ Windows placed via 'MCMonad.ManageHook.doFloatNative', each with
      -- its last on-screen frame. A native float is placed only on show
      -- or when its workspace takes it to another display. Its size
      -- belongs to the application.
      --
      -- Added by 'doFloatNative' itself, with the frame the window had
      -- then, and kept current from live 'MCMonad.IPC.WindowFrameChanged'
      -- events while the window is mapped. Every pass of
      -- 'MCMonad.Operations.windows' drops the entries whose window no
      -- longer floats ('MCMonad.Operations.stillNative').
    , movingNatives    :: !(Set WindowRef)
      -- ^ Native floats sent to another display. Until their first frame
      -- there or a user click, a report from the old display is not a
      -- title-bar drag. Only visible native floats can be in flight.
    , lastSaveAt       :: !(Maybe UTCTime)
      -- ^ Wall clock of the most recent 'MCMonad.Operations.saveStateIO'
      -- call. The 'windows' transition skips its post-mutation save when
      -- this is set and less than the throttle window has elapsed, so a
      -- burst of focus-follows-mouse or other rapid state changes
      -- doesn't fan out to a save per call. 'restart' bypasses the
      -- throttle so a Mod-q reload still writes the freshest snapshot
      -- before 'exec'.
    , timers           :: ![Timer]
      -- ^ All running countdown timers. Owned here (the brain is the
      -- source of truth), persisted across restart via
      -- 'MCMonad.Persistence.SerialState', and pushed to mcmonad-core
      -- for rendering by 'MCMonad.Operations.pushTimers'. See 'Timer'.
    , nextTimerId      :: !Int
      -- ^ Monotonic counter for the next 'Timer' id. Persisted alongside
      -- 'timers' so ids never repeat across a restart — the daemon's
      -- fired-id guard relies on uniqueness.
    , focusIntent      :: !(Maybe FocusIntent)
      -- ^ The window 'MCMonad.Operations.windows' most-recently told
      -- macOS to focus. While set, mcmonad's StackSet is the source of
      -- truth for focus: AX\/NSWorkspace events that match this target
      -- are confirmations (no-op), events for a different window of
      -- the same app are intra-app focus changes (accepted and clear
      -- the intent), and any other divergent event triggers a re-issue
      -- of 'FocusWindow' to push macOS back to the target. A bounded
      -- countdown on 're-issues remaining' prevents the algorithm from
      -- looping forever in a pathological case and lets user-initiated
      -- focus changes from outside mcmonad eventually take effect.
      -- See the 'FocusIntent' note at the end of this module.
    , pendingFocusQueries :: ![WindowRef -> M ()]
      -- ^ What to do with the answers to the 'MCMonad.IPC.QueryFocusedWindow'
      -- commands still in flight, oldest first. The daemon answers every
      -- query exactly once and in order, with either
      -- 'MCMonad.IPC.FocusedWindowQueryResponse' or
      -- 'MCMonad.IPC.FocusedWindowQueryEmpty', so the head of this list
      -- always belongs to the next answer. A single slot was not enough:
      -- every app switch asks (see 'MCMonad.Main.confirmFrontAppChange'),
      -- and a close-window keypress that asked a moment earlier had its
      -- answer handed to the wrong caller. Callers ask because 'windowset'
      -- cannot tell them: it omits 'MCMonad.ManageHook.doIgnore'd windows.
    , pendingWorkspaceFocus :: !(Maybe WorkspaceFocusCheck)
    , suppressFrontAppUntil :: !(Maybe UTCTime)
      -- ^ Native focus notifications and replies can repeat after the
      -- focused window closes. A physical click clears this deadline.
    , emptyWorkspaceGuardUntil :: !(Maybe UTCTime)
      -- ^ Set by 'MCMonad.Operations.windows' whenever a pass leaves the
      -- current workspace empty (switching to one, or closing its last
      -- window): spawning something there next can bounce
      -- 'FrontAppChanged' through the previously frontmost app for a
      -- stretch (observed anywhere from ~150ms to ~700ms) while the new
      -- app's process hands off to its real one, and that bounce passes
      -- 'MCMonad.Main.confirmFrontAppChange's AX check just as readily
      -- as a genuine switch. A bounce can repeat. This deadline is
      -- cleared instead by whichever comes first: a 'WindowCreated' (the
      -- thing being waited for has shown up) or a 'UserMouseDown' (an
      -- actual physical click always wins), with the deadline itself
      -- only a fallback cap.
    , unmanagedOrigin  :: !(Map.Map Int32 (String, UTCTime))
      -- ^ pid → (workspace tag, time) of the pid's most recently
      -- destroyed *last* window. Some apps (Gecko\/LibreWolf) destroy
      -- and recreate their NSWindow across a native-fullscreen
      -- round-trip, so the replacement arrives as a brand-new
      -- CGWindowID; 'MCMonad.Operations.manage' consults this map to
      -- route it back to the workspace the destroyed window lived on
      -- instead of dropping it on whatever workspace happens to be
      -- current. Recorded only when the destroyed window was the pid's
      -- last (multi-window apps keep the plain current-workspace
      -- placement), consumed on first use, and entries expire after
      -- 'MCMonad.Operations.unmanagedOriginTTL'. Deliberately not
      -- persisted: pids don't survive the reboots that persistence
      -- exists for, and a Mod-q mid-fullscreen is a corner we accept.
    , reclaimOrigin    :: !(Map.Map WindowRef (Departed, UTCTime))
      -- ^ Exact window → (its place, time) for /every/ window that leaves
      -- management, not just a pid's last one.
      --
      -- mcmonad-core's reconcile sweep re-offers any live, manageable
      -- window the brain isn't holding, which closes the hole where a
      -- window lost to a bogus destroy stayed on screen forever with
      -- nobody to park it. But a re-offer arrives as a plain
      -- 'WindowCreated', so without this map the window would come back
      -- on whatever workspace happens to be current — the same window,
      -- same CGWindowID, teleported. 'unmanagedOrigin' can't cover it:
      -- that one is keyed by pid and deliberately skips multi-window
      -- apps, because a genuinely new window of a running app does
      -- belong on the current workspace.
      --
      -- Keyed by 'WindowRef', so a hit means /this exact window/ came
      -- back, which is only possible when it never really died. Short
      -- TTL ('MCMonad.Operations.reclaimOriginTTL') — the sweep runs
      -- every 2s, so a real reclaim lands almost immediately, and a tight
      -- window bounds any chance of a recycled CGWindowID matching a
      -- stale entry. Consumed on first use. Not persisted, for the same
      -- reason as 'unmanagedOrigin'.
      --
      -- The window goes back to its own slot and floating state without
      -- meeting the manage hook again
      -- ('MCMonad.Operations.restorePlacement'). A window in native
      -- fullscreen is the usual case, and what it reports about itself
      -- there (no usable zoom button) is not what it is.
    , pendingRestore   :: !(Map.Map WindowRef (PendingWindow WindowRef))
      -- ^ Saved windows the daemon has not confirmed yet, keyed by the
      -- exact identity they will come back under. Consulted by
      -- 'MCMonad.Operations.restorePlacement' before the manage hook on
      -- every 'WindowCreated', so a late-enumerated window returns to
      -- its own workspace instead of landing on the current one.
      -- Persisted (merged into the saved stacks), so a restart in the
      -- middle of a restore loses nothing. Entries leave only on
      -- positive evidence: the window is reported, its process is
      -- gone (checked at restore), or the daemon reports it destroyed.
    }

-- | The workspace indicator precedes any mouse warp. The complete
-- snapshot follows it, and is also refreshed for a title change.
data SnapshotPoint = Indicator | WindowSnapshot

-- | Keep the four public fields of MConf available to existing configs.
-- Only a runtime that installs a hook publishes desktop snapshots.
data MConf = Environment !Connection !Text !(IORef (Maybe StateSnapshot))
                         !(IORef Bool) !(SnapshotPoint -> M ()) !Profile

pattern MConf :: Connection -> Text -> IORef (Maybe StateSnapshot) -> IORef Bool -> MConf
pattern MConf { connection, layoutDefault, latestSnapshot, saveArmed } <-
    Environment connection layoutDefault latestSnapshot saveArmed _ _
  where
    MConf conn layout snap armed = Environment conn layout snap armed (const (pure ())) Desktop
{-# COMPLETE MConf #-}

withStateProfile :: Profile -> MConf -> MConf
withStateProfile profile (Environment conn layout snap armed hook _) =
    Environment conn layout snap armed hook profile

stateProfile :: MConf -> Profile
stateProfile (Environment _ _ _ _ _ profile) = profile

withSnapshotHook :: (SnapshotPoint -> M ()) -> MConf -> MConf
withSnapshotHook hook (Environment conn layout snap armed _ profile) =
    Environment conn layout snap armed hook profile

notifySnapshot :: SnapshotPoint -> M ()
notifySnapshot point = do
    Environment _ _ _ _ hook _ <- ask
    hook point

-- | The M monad: ReaderT for config/connection, StateT for window manager state,
-- IO at the bottom. This mirrors xmonad's X monad but communicates with a
-- Swift daemon instead of X11.
newtype M a = M (ReaderT MConf (StateT MState IO) a)
    deriving (Functor, Applicative, Monad, MonadIO,
              MonadState MState, MonadReader MConf)

-- | Run an M action with the given config and initial state.
runM :: MConf -> MState -> M a -> IO (a, MState)
runM conf st (M m) = runStateT (runReaderT m conf) st

-- | A synchronous exception rolls the hook back to its input state.
-- Asynchronous cancellation belongs to the enclosing runtime.
catchM :: M a -> M a -> M a
catchM (M primary) (M fallback) = M $ ReaderT $ \conf -> StateT $ \st ->
    Action.orElse (runStateT (runReaderT primary conf) st)
                  (runStateT (runReaderT fallback conf) st)

-- | Run user code. Return Nothing on synchronous failure.
userCode :: M a -> M (Maybe a)
userCode act = catchM (Just <$> act) (return Nothing)

-- | Run user code with a default value on failure.
userCodeDef :: a -> M a -> M a
userCodeDef defVal act = catchM act (return defVal)

-- | Convenient alias for 'liftIO'.
io :: MonadIO m => IO a -> m a
io = liftIO

-- | Access the IPC connection.
withConnection :: (Connection -> M a) -> M a
withConnection f = asks connection >>= f

-- | Access the current window set.
withWindowSet :: (WindowSet -> M a) -> M a
withWindowSet f = gets windowset >>= f
