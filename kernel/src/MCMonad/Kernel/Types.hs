{-# LANGUAGE GeneralizedNewtypeDeriving #-}

-- | The identity and coordinates the window manager gets from macOS.
-- Ownership of a live window is the pair, but some WindowServer operations
-- address a window by number alone. A desktop must be unique on both.
module MCMonad.Kernel.Types
    ( WindowRef(..), ScreenId(..), ScreenDetail(..), Rectangle(..), Desktop
    ) where

import Data.Int (Int32)
import Data.Word (Word32)
import GHC.Generics (Generic)
import qualified XMonad.StackSet as W

-- | Stable within a WindowServer session, including a brain restart.
-- A window recreated after logout is managed afresh.
data WindowRef = WindowRef
    { wrWindowId :: !Word32
    , wrPid      :: !Int32
    } deriving (Eq, Ord, Show, Read, Generic)

-- | Screen identifier.
newtype ScreenId = S Int
    deriving (Eq, Ord, Show, Read, Enum, Num, Integral, Real)

-- | Physical screen geometry.
data ScreenDetail = SD { screenRect :: !Rectangle }
    deriving (Eq, Show, Read)

-- | A rectangle in macOS screen coordinates (origin top-left, doubles).
data Rectangle = Rectangle
    { rect_x :: !Double
    , rect_y :: !Double
    , rect_w :: !Double
    , rect_h :: !Double
    } deriving (Eq, Show, Read, Generic)

-- | The layout is a parameter. Decisions need no layout instance or IO.
type Desktop l = W.StackSet String l WindowRef ScreenId ScreenDetail
