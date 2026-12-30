module Properties (allProperties) where

import qualified Properties.StackSet as StackSet
import qualified Properties.Focus as Focus
import qualified Properties.Persistence as Persistence
import qualified Properties.Displays as Displays
import qualified Properties.Geometry as Geometry
import qualified Properties.Lifecycle as Lifecycle
import qualified Properties.Wire as Wire
import Test.QuickCheck (Property)

allProperties :: [(String, Property)]
allProperties = concat
    [ StackSet.properties
    , Focus.properties
    , Persistence.properties
    , Displays.properties
    , Geometry.properties
    , Lifecycle.properties
    , Wire.properties
    ]
