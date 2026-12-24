{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}

module MCMonad.ManageHook
    ( -- * Types
      ManageHook
    , Query(..)
      -- * Running hooks
    , runManageHook
      -- * Combinators
    , composeAll, composeOne
    , idHook
    , (-->), (=?), (<&&>), (<||>), (<+>)
      -- * Predicates
    , className, appName, title, bundleId
    , isDialog, isFixedSize, hasCloseButton, hasFullscreenButton
    , subrole
      -- * Actions
    , doFloat, doFloatNative, doShift, doIgnore
      -- * Default
    , defaultManageHook
    ) where

import Control.Monad.Reader
import Data.Monoid (Endo(..))
import qualified Data.Map.Strict as M
import Data.Text (Text)
import qualified XMonad.StackSet as W

import MCMonad.Core
import MCMonad.IPC (WindowInfo(..))

-- ---------------------------------------------------------------------------
-- Types

-- | A query on a newly created window. Has access to the 'WindowInfo'
-- provided by the Swift daemon and can run 'M' actions.
newtype Query a = Query (ReaderT WindowInfo M a)
    deriving (Functor, Applicative, Monad, MonadIO)

-- | A manage hook: given window info, produce a monoid of 'WindowSet'
-- transformations. Uses 'Endo' so that hooks compose naturally via 'Semigroup'
-- and 'Monoid' -- matching xmonad's pattern exactly.
type ManageHook = Query (Endo WindowSet)

instance Semigroup a => Semigroup (Query a) where
    Query a <> Query b = Query $ (<>) <$> a <*> b

instance Monoid a => Monoid (Query a) where
    mempty = Query $ return mempty

-- ---------------------------------------------------------------------------
-- Running hooks

-- | Run a manage hook against a window, producing the 'WindowSet'
-- transformation.
runManageHook :: ManageHook -> WindowInfo -> M (Endo WindowSet)
runManageHook (Query q) wi = runReaderT q wi

-- ---------------------------------------------------------------------------
-- Combinators

-- | Compose a list of manage hooks. All matching hooks are applied in order.
composeAll :: [ManageHook] -> ManageHook
composeAll = mconcat

-- | Try each hook in order, using the first one that returns a non-identity
-- transformation. Returns 'mempty' if none match.
composeOne :: [Query (Maybe (Endo WindowSet))] -> ManageHook
composeOne [] = mempty
composeOne (q:qs) = Query $ do
    Query inner <- return q
    result <- inner
    case result of
        Just endo -> return endo
        Nothing   -> let Query rest = composeOne qs in rest

-- | Identity hook -- does nothing.
idHook :: ManageHook
idHook = mempty

-- | If the predicate matches, apply the action. This is the primary hook
-- combinator, matching xmonad's @==>@.
(-->) :: Query Bool -> ManageHook -> ManageHook
p --> f = do
    b <- p
    if b then f else mempty

infixr 0 -->

-- | Test equality of a query result.
(=?) :: Eq a => Query a -> a -> Query Bool
q =? x = (== x) <$> q

infix 4 =?

-- | Logical AND of two 'Query Bool' values.
(<&&>) :: Query Bool -> Query Bool -> Query Bool
(<&&>) = liftA2 (&&)

infixr 3 <&&>

-- | Logical OR of two 'Query Bool' values.
(<||>) :: Query Bool -> Query Bool -> Query Bool
(<||>) = liftA2 (||)

infixr 2 <||>

-- | Combine two manage hooks: both are applied.
(<+>) :: ManageHook -> ManageHook -> ManageHook
(<+>) = (<>)

infixr 5 <+>

-- ---------------------------------------------------------------------------
-- Predicates (selectors)

-- | Query the window title.
title :: Query (Maybe Text)
title = Query $ asks wiTitle

-- | Query the application name (e.g. "Safari").
appName :: Query (Maybe Text)
appName = Query $ asks wiAppName

-- | Query the bundle identifier (e.g. "com.apple.Safari").
-- On macOS this is the closest analogue to xmonad's @className@.
bundleId :: Query (Maybe Text)
bundleId = Query $ asks wiBundleId

-- | Query the class name. On macOS this maps to the bundle identifier;
-- provided for xmonad API compatibility.
className :: Query (Maybe Text)
className = bundleId

-- | Query the AX subrole (e.g. "AXStandardWindow", "AXDialog").
subrole :: Query (Maybe Text)
subrole = Query $ asks wiSubrole

-- | Is this window a dialog?
isDialog :: Query Bool
isDialog = Query $ asks wiIsDialog

-- | Is this window fixed-size (min size == max size)?
isFixedSize :: Query Bool
isFixedSize = Query $ asks wiIsFixedSize

-- | Does this window have a close button?
hasCloseButton :: Query Bool
hasCloseButton = Query $ asks wiHasCloseButton

-- | Does this window have a fullscreen/zoom button?
hasFullscreenButton :: Query Bool
hasFullscreenButton = Query $ asks wiHasFullscreenButton

-- ---------------------------------------------------------------------------
-- Actions

-- | Float the window over its whole screen: the stored rectangle is the
-- unit 'W.RationalRect' (0, 0, 1, 1), which 'Operations.windows' resolves
-- against the screen and writes on every layout pass. To float a window
-- where its application put it, use 'doFloatNative'.
doFloat :: ManageHook
doFloat = Query $ do
    wi <- ask
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    return $ Endo $ W.float wr (W.RationalRect 0 0 1 1)

-- | Shift the window to the named workspace.
doShift :: String -> ManageHook
doShift ws = Query $ do
    wi <- ask
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    return $ Endo $ \wset -> W.shiftWin ws wr wset

-- | Ignore the window: remove it from the 'WindowSet' entirely so it is
-- not managed. The window will keep its original position.
doIgnore :: ManageHook
doIgnore = Query $ do
    wi <- ask
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    return $ Endo $ W.delete' wr

-- | Like 'doFloat', but mcmonad never writes a frame for it — neither
-- when placing it nor on any later layout pass. The window's own
-- position and size stand. Still a normal managed window otherwise: it
-- gets a home workspace, and parks \/ shows with it like any other.
doFloatNative :: ManageHook
doFloatNative = Query $ do
    wi <- ask
    let wr = WindowRef (wiWindowId wi) (wiPid wi)
    lift $ modify $ \s -> s
        -- Seed with its frame at manage time, so a park/restore cycle
        -- before the first 'WindowFrameChanged' still has somewhere to
        -- restore it to.
        { nativeFloats = M.insert wr (wiFrame wi) (nativeFloats s) }
    return $ Endo $ W.float wr (W.RationalRect 0 0 1 1)

-- ---------------------------------------------------------------------------
-- Default manage hook

-- | Default window classification heuristics, derived from OmniWM's
-- WindowDecisionKernel. Dialogs, fixed-size windows, and most windows without
-- a fullscreen button are floated where the application put them, at the
-- size it chose ('doFloatNative'). 'doFloat' would ask each of them to
-- fill the screen: a picture-in-picture popup grew to cover every tiled
-- window, and a resize by its own edges was undone on the next focus
-- change.
defaultManageHook :: ManageHook
defaultManageHook =
    isDialog <||> isFixedSize <||> fmap not (hasFullscreenButton <||> terminalWindow)
        --> doFloatNative
  where
    -- Ghostty can launch a resizable terminal without a fullscreen button
    -- on all four AX reads. Don't float it over the other terminals.
    terminalWindow = bundleId =? Just "com.mitchellh.ghostty"
                <&&> subrole =? Just "AXStandardWindow"
