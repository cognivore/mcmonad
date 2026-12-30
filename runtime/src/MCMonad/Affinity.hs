-- | The original configuration API, backed by the pure window manager.
module MCMonad.Affinity
    ( -- * Roles and rules
      ScreenRole(..)
    , roleName, parseRole
    , AffinityRule(..)
    , ViewMode(..)
      -- * Resolution
    , resolveAffinity
    , splitChunks
    , screenForRole
      -- * StackSet operations
    , viewOn
    , placeForRoles
    , viewByRole
    , focusByRole
    ) where

import MCMonad.Kernel.Affinity
