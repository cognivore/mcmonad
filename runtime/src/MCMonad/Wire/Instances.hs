{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-orphans #-}

-- | Keep the public JSON instances in scope for every existing importer
-- of MCMonad.Core. Their wire representation belongs to this process.
-- The kernel has no dependency on the codec or the socket protocol.
module MCMonad.Wire.Instances (windowFields) where

import Data.Aeson (FromJSON(..), ToJSON(..), (.=), (.:))
import qualified Data.Aeson as Aeson
import Data.Aeson.Types (Pair)
import MCMonad.Kernel.Geometry (validFrame)
import MCMonad.Kernel.Types (WindowRef(..), Rectangle(..))

instance FromJSON WindowRef where
    parseJSON = Aeson.withObject "WindowRef" $ \v ->
        WindowRef <$> v .: "windowId" <*> v .: "pid"

-- Some commands inline this pair. Keep the two forms in agreement.
windowFields :: WindowRef -> [Pair]
windowFields (WindowRef wid pid) = ["windowId" .= wid, "pid" .= pid]

instance ToJSON WindowRef where
    toJSON = Aeson.object . windowFields

instance FromJSON Rectangle where
    parseJSON = Aeson.withObject "Rectangle" $ \v -> do
        frame <- Rectangle <$> v .: "x" <*> v .: "y" <*> v .: "w" <*> v .: "h"
        if validFrame frame then pure frame
        else fail "A usable rectangle needs finite edges and nonnegative dimensions"

instance ToJSON Rectangle where
    toJSON (Rectangle x y w h) =
        Aeson.object ["x" .= x, "y" .= y, "w" .= w, "h" .= h]
