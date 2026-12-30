-- | Claim requests on the event loop. The startup policy and fresh StackSet
-- both have to permit the operation before it can affect the desktop.
module MCMonad.Control.Handler (controlEvent) where

import Data.Time.Clock.POSIX (getPOSIXTime)
import qualified XMonad.StackSet as W

import MCMonad.Core
import qualified MCMonad.Control as Control
import MCMonad.IPC (Command(WorkspaceReply), Event(WorkspaceRequest), LinkNotice(..), sendCommand)
import MCMonad.Links (senderWorkspace)
import MCMonad.Runtime.Operations (revealing, viewWorkspace, windows)

controlEvent :: Bool -> Event -> Maybe (M ())
controlEvent enabled (WorkspaceRequest ident issued senders request) = Just $ do
    now <- io (realToFrac <$> getPOSIXTime)
    ws <- gets windowset
    pinned <- gets sticky
    let failed e = WorkspaceReply ident Nothing (Control.Failed e)
        confirmed route = WorkspaceReply ident route . Control.Confirmed . Control.snapshot
        decision
            | not enabled = Left Control.Disabled
            | not (issued <= now && now - issued <= 2) = Left Control.Expired
            | otherwise = request >>= \r -> Control.plan r pinned ws
    reply <- case decision of
        Left e -> pure (failed e)
        Right Nothing -> pure (confirmed Nothing ws)
        Right (Just change) -> userCodeDef (failed Control.Unconfirmed) $ do
            let from = senderWorkspace senders ws
                to = Control.destination change
                notice | from == Just to = Nothing
                       | otherwise = Just (LinkNotice from (Just to))
            revealing $ case change of
                Control.Select tag -> viewWorkspace tag
                Control.Move w tag -> windows (W.shiftWin tag w)
            after <- gets windowset
            pure $ if Control.observed change after
                then confirmed notice after
                else failed Control.Unconfirmed
    withConnection $ \conn -> io $ sendCommand conn reply
controlEvent _ _ = Nothing
