-- | The version and image content hashes strato-setup writes into a node's
-- docker-compose.yml, read from the installed @BUILD_METADATA@ when it runs
-- (see "Strato.Version.Metadata" for where it looks).
--
-- Unlike the node's own version string, which falls back to @unknown@, a
-- missing file or key is an error here: made-up image tags would point the
-- node at images that do not exist, or at the wrong ones.
module Blockchain.Init.BuildMetadata
  ( BuildMetadata(..)
  , buildMetadataKeys
  , buildMetadataFromPairs
  , loadBuildMetadataFrom
  , loadBuildMetadata
  ) where

import Data.List (intercalate)
import Data.Maybe (fromMaybe)
import Strato.Version.Metadata (loadMetadataFrom, metadataEnvVar, metadataSearchPaths)

data BuildMetadata = BuildMetadata
  { version :: String
  , hashStrato :: String
  , hashAppBackend :: String
  , hashAppUi :: String
  , hashSmd :: String
  , hashApex :: String
  , hashPostgrest :: String
  , hashPostgres :: String
  , hashNginx :: String
  , hashPrometheus :: String
  , hashLocalAuth :: String
  } deriving (Eq, Show)

-- | The keys strato-setup needs, in the order the Makefile writes them.
buildMetadataKeys :: [String]
buildMetadataKeys =
  [ "VERSION"
  , "HASH_STRATO"
  , "HASH_APP_BACKEND"
  , "HASH_APP_UI"
  , "HASH_SMD"
  , "HASH_APEX"
  , "HASH_POSTGREST"
  , "HASH_POSTGRES"
  , "HASH_NGINX"
  , "HASH_PROMETHEUS"
  , "HASH_LOCAL_AUTH"
  ]

-- | The record from the pairs of the file at the given path, or an error that
-- names the missing keys, the file and the paths searched. An empty value
-- counts as missing: it would make a tag such as @strato:19.18-@.
buildMetadataFromPairs :: [FilePath] -> FilePath -> [(String, String)] -> Either String BuildMetadata
buildMetadataFromPairs searched path pairs =
  case [ key | key <- buildMetadataKeys, null (get key) ] of
    [] -> Right BuildMetadata
      { version = get "VERSION"
      , hashStrato = get "HASH_STRATO"
      , hashAppBackend = get "HASH_APP_BACKEND"
      , hashAppUi = get "HASH_APP_UI"
      , hashSmd = get "HASH_SMD"
      , hashApex = get "HASH_APEX"
      , hashPostgrest = get "HASH_POSTGREST"
      , hashPostgres = get "HASH_POSTGRES"
      , hashNginx = get "HASH_NGINX"
      , hashPrometheus = get "HASH_PROMETHEUS"
      , hashLocalAuth = get "HASH_LOCAL_AUTH"
      }
    missing -> Left $
      "BUILD_METADATA at " ++ path ++ " has no (or an empty) " ++ intercalate ", " missing
        ++ " (searched: " ++ intercalate ", " searched ++ "). "
        ++ "Re-run make to regenerate and install it, or point " ++ metadataEnvVar ++ " at a complete one."
  where
    get key = fromMaybe "" (lookup key pairs)

-- | The build metadata from the first @BUILD_METADATA@ among the paths, or an
-- error naming what is missing and the paths searched.
loadBuildMetadataFrom :: [FilePath] -> IO (Either String BuildMetadata)
loadBuildMetadataFrom searched = do
  found <- loadMetadataFrom searched
  pure $ case found of
    Nothing -> Left $
      "No BUILD_METADATA found, needed for the image tags (" ++ intercalate ", " buildMetadataKeys
        ++ "); searched: " ++ intercalate ", " searched ++ ". "
        ++ "Run make to generate and install it, or point " ++ metadataEnvVar ++ " at one."
    Just (path, pairs) -> buildMetadataFromPairs searched path pairs

-- | 'loadBuildMetadataFrom' over this process's search paths.
loadBuildMetadata :: IO (Either String BuildMetadata)
loadBuildMetadata = metadataSearchPaths >>= loadBuildMetadataFrom
