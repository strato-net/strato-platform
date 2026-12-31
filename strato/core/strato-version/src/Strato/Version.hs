{-# LANGUAGE ScopedTypeVariables #-}

module Strato.Version
  ( stratoVersion
  , stratoVersionTag
  ) where

import Control.Exception (IOException, try)
import Strato.Version.Metadata (metadataSearchPaths, readStratoVersion, unknownVersion)
import System.IO.Unsafe (unsafePerformIO)

-- | The build's @VERSION@ (e.g. @19.18-82b05c4@), read once from the
-- installed @BUILD_METADATA@ (see "Strato.Version.Metadata"), or @unknown@
-- when there is none: what a node reports about itself must never stop it.
stratoVersionTag :: String
stratoVersionTag = unsafePerformIO $ do
  result <- try (metadataSearchPaths >>= readStratoVersion)
  pure $ either (\(_ :: IOException) -> unknownVersion) id result
{-# NOINLINE stratoVersionTag #-}

stratoVersion :: String
stratoVersion = stratoVersionTag
{-# NOINLINE stratoVersion #-}
