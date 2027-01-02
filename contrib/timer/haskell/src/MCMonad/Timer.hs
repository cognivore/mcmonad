{-# LANGUAGE OverloadedStrings #-}

-- | The daemon renders timers and reports when they fire. Only this
-- extension creates, changes, persists and journals countdowns.
module MCMonad.Timer
    ( timerEvent, pushTimers, syncTimers, nowEpoch
    , journalStarted, journalSnoozed, journalFired, journalCancelled
    , journalDismissed, journalJumped
    ) where

import Control.Exception (IOException, catch)
import Control.Monad (when)
import Data.Aeson ((.=))
import qualified Data.Aeson as Aeson
import Data.Aeson.Types (Pair)
import qualified Data.ByteString.Lazy as LBS
import Data.List (find)
import Data.Time.Clock (getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format.ISO8601 (iso8601Show)
import System.Directory (createDirectoryIfMissing, getHomeDirectory)
import System.FilePath ((</>), takeDirectory)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (Command(SetTimers), Event(..), sendToCore)
import MCMonad.Runtime.Operations (revealing, saveNow, viewWorkspace, whenJust)

timerEvent :: Event -> Maybe (M ())
timerEvent event = case event of
    TimerStart seconds label -> Just $
        gets (W.currentTag . windowset) >>= addTimer journalStarted seconds label
    TimerSnooze seconds label workspace -> Just $
        addTimer journalSnoozed seconds label workspace
    TimerFired tid -> Just (removeTimer journalFired tid)
    TimerCancel tid -> Just (removeTimer journalCancelled tid)
    TimerCancelAll -> Just $ do
        gets timers >>= mapM_ journalCancelled
        modify $ \s -> s { timers = [] }
        syncTimers
    TimerDismiss label workspace -> Just (journalDismissed label workspace)
    TimerJump label workspace -> Just $ do
        journalJumped label workspace
        known <- gets (any ((== workspace) . W.tag) . W.workspaces . windowset)
        when known $ revealing $ viewWorkspace workspace
    _ -> Nothing

removeTimer :: (Timer -> M ()) -> Int -> M ()
removeTimer journal tid = do
    running <- gets timers
    whenJust (find ((== tid) . tmId) running) journal
    modify $ \s -> s { timers = filter ((/= tid) . tmId) running }
    syncTimers

-- Check the absolute deadline and next ID before publishing anything.
-- An interval that fits in isolation may overflow after adding the epoch.
addTimer :: (Double -> Timer -> M ()) -> Double -> String -> String -> M ()
addTimer journal seconds label ws = do
    now <- io nowEpoch
    nid <- gets nextTimerId
    let deadline = now + seconds
    if nid <= 0 || nid == maxBound then
        io $ logTS "Cannot allocate a fresh timer ID. No timer was added. Check the saved timer sequence."
    else if seconds > 0 && fitsCountdown seconds && fitsCountdown deadline then do
        let t = Timer nid label deadline ws (Just seconds)
        modify $ \s -> s { timers = timers s ++ [t], nextTimerId = nid + 1 }
        syncTimers
        journal seconds t
    else io $ logTS "The countdown or deadline is outside the supported range. No timer was added. Use a shorter interval."

-- | Current wall-clock time as POSIX epoch seconds (UTC). Matches the
-- daemon's @Date().timeIntervalSince1970@ exactly, so a 'Timer.tmFireAt'
-- computed here lines up with mcmonad-core's countdown.
nowEpoch :: IO Double
nowEpoch = realToFrac <$> getPOSIXTime

-- | Ship the current timer list to mcmonad-core for rendering and firing.
-- Called on startup (to resume restored timers) and after every timer
-- mutation. Sends the full list — the daemon treats it as authoritative.
pushTimers :: M ()
pushTimers = gets timers >>= sendToCore . SetTimers

-- | Resync after a timer mutation: push the new list to the daemon and
-- persist it. The single funnel every timer event handler calls.
syncTimers :: M ()
syncTimers = pushTimers >> saveNow

-- ---------------------------------------------------------------------------
-- Timer activity journal
--
-- An append-only JSONL log of every timer lifecycle event, written to
-- @~/.local/state/mcmonad/timers.jsonl@. Unlike the state file (a snapshot,
-- overwritten on each save) this is a permanent history, so the user can
-- reconstruct what they were doing at the computer after the fact. One
-- self-contained JSON object per line: a UTC @ts@, the @event@ name, and
-- the event-specific fields (label, workspace, durations). Best-effort —
-- a write failure is logged but never raised, so journalling can't take
-- down the WM (same discipline as 'saveStateIO').

-- | Path to the timer activity journal (XDG state dir).
getTimerJournalFile :: IO FilePath
getTimerJournalFile = do
    home <- getHomeDirectory
    return (home </> ".local" </> "state" </> "mcmonad" </> "timers.jsonl")

-- | Format an absolute POSIX-epoch-seconds timestamp (as carried by
-- 'MCMonad.Core.Timer.tmFireAt') as an ISO-8601 UTC string.
isoFromEpoch :: Double -> String
isoFromEpoch = iso8601Show . posixSecondsToUTCTime . realToFrac

-- | Append one timer event to the journal: a UTC @ts@, the @event@ name,
-- then the supplied fields. The single low-level writer the typed
-- @journal*@ helpers funnel through.
journalTimer :: String -> [Pair] -> M ()
journalTimer event extra = io $ do
    now <- getCurrentTime
    let obj  = Aeson.object (("ts" .= iso8601Show now) : ("event" .= event) : extra)
        line = Aeson.encode obj <> LBS.singleton 0x0A  -- one object per line
    (do f <- getTimerJournalFile
        createDirectoryIfMissing True (takeDirectory f)
        LBS.appendFile f line)
        `catch` \e ->
            logTS $ "mcmonad: timer journal write failed: "
                ++ show (e :: IOException)

-- | Common identity fields shared by most journal events.
timerIdentity :: Timer -> [Pair]
timerIdentity t =
    [ "id" .= tmId t, "label" .= tmLabel t, "workspace" .= tmWorkspace t ]

journalStarted, journalSnoozed :: Double -> Timer -> M ()
journalStarted = journalCountdown "started"
journalSnoozed = journalCountdown "snoozed"

journalCountdown :: String -> Double -> Timer -> M ()
journalCountdown event secs t = journalTimer event $
    timerIdentity t ++
    [ "durationSec" .= (round secs :: Int), "fireAt" .= isoFromEpoch (tmFireAt t) ]

-- | A timer reached its deadline.
journalFired :: Timer -> M ()
journalFired t = journalTimer "fired" (timerIdentity t)

-- | A still-running timer was cancelled; records how much time was left.
journalCancelled :: Timer -> M ()
journalCancelled t = do
    now <- io nowEpoch
    journalTimer "cancelled" $
        timerIdentity t ++ [ "remainingSec" .= (round (max 0 (tmFireAt t - now)) :: Int) ]

-- | A reminder card was dismissed (the timer had already fired).
journalDismissed :: String -> String -> M ()
journalDismissed lbl ws =
    journalTimer "dismissed" [ "label" .= lbl, "workspace" .= ws ]

-- | The user jumped to a timer's origin workspace from its reminder card.
journalJumped :: String -> String -> M ()
journalJumped lbl ws =
    journalTimer "jumped" [ "label" .= lbl, "workspace" .= ws ]
