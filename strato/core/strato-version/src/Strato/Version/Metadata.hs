{-# LANGUAGE ScopedTypeVariables #-}

-- | Run-time access to the build's @BUILD_METADATA@ file (@KEY=VALUE@ lines:
-- @VERSION@ and the image content hashes, written by @make@).
--
-- The file is read when a program runs, not embedded at compile time:
-- @make@ rewrites it on every commit, and a compile-time dependency on it
-- rebuilt every package downstream of the reader each time. The build
-- installs it next to the binaries instead: @\/etc\/strato@ in the strato
-- image, @~\/.local\/share\/strato@ on a host.
module Strato.Version.Metadata
  ( metadataFileName
  , metadataEnvVar
  , unknownVersion
  , parseMetadata
  , metadataCandidates
  , metadataSearchPaths
  , findMetadataFile
  , readMetadataFile
  , loadMetadataFrom
  , lookupMetadata
  , readStratoVersion
  ) where

import Control.Exception (IOException, evaluate, try)
import Control.Monad (filterM)
import Data.Maybe (fromMaybe)
import System.Directory (doesFileExist, makeAbsolute)
import System.Environment (getExecutablePath, lookupEnv)
import System.FilePath (takeDirectory, (</>))

metadataFileName :: FilePath
metadataFileName = "BUILD_METADATA"

-- | Names a @BUILD_METADATA@ file to use ahead of the installed ones.
metadataEnvVar :: String
metadataEnvVar = "STRATO_BUILD_METADATA"

-- | The version reported when no @BUILD_METADATA@ (or no @VERSION@ in it) is
-- found.
unknownVersion :: String
unknownVersion = "unknown"

-- | The @KEY=VALUE@ pairs of a @BUILD_METADATA@ file, in file order. Lines
-- without an @=@ are skipped; the value is everything after the first @=@.
parseMetadata :: String -> [(String, String)]
parseMetadata contents =
  [ (key, drop 1 rest)
  | line <- lines contents
  , let (key, rest) = break (== '=') line
  , not (null rest)
  ]

-- | Where to look for @BUILD_METADATA@, first match wins, given the value of
-- @$STRATO_BUILD_METADATA@, the running executable's path and @$HOME@:
--
-- 1. @$STRATO_BUILD_METADATA@
-- 2. @\/etc\/strato\/BUILD_METADATA@ (the strato image)
-- 3. @\<executable dir\>\/..\/share\/strato\/BUILD_METADATA@
-- 4. @$HOME\/.local\/share\/strato\/BUILD_METADATA@ (a host's @make@ install)
metadataCandidates :: Maybe FilePath -> FilePath -> Maybe FilePath -> [FilePath]
metadataCandidates override exe home =
  [ path | Just path <- [nonEmpty override] ]
    ++ [ "/etc" </> "strato" </> metadataFileName
       , takeDirectory exe </> ".." </> "share" </> "strato" </> metadataFileName
       ]
    ++ [ h </> ".local" </> "share" </> "strato" </> metadataFileName | Just h <- [nonEmpty home] ]

-- | 'metadataCandidates' for this process. A relative @$STRATO_BUILD_METADATA@
-- is resolved against the current directory now, so the list stays valid if
-- the process changes directory later.
metadataSearchPaths :: IO [FilePath]
metadataSearchPaths = do
  override <- lookupEnv metadataEnvVar
  override' <- traverse makeAbsolute (nonEmpty override)
  exe <- getExecutablePath
  home <- lookupEnv "HOME"
  pure $ metadataCandidates override' exe home

-- | An unset and an empty environment variable alike mean "not given".
nonEmpty :: Maybe String -> Maybe String
nonEmpty (Just s) | not (null s) = Just s
nonEmpty _ = Nothing

-- | The first of the paths that is an existing file.
findMetadataFile :: [FilePath] -> IO (Maybe FilePath)
findMetadataFile paths = do
  existing <- filterM doesFileExist paths
  pure $ case existing of
    path : _ -> Just path
    [] -> Nothing

-- | Reads and parses one @BUILD_METADATA@ file, strictly.
readMetadataFile :: FilePath -> IO [(String, String)]
readMetadataFile path = do
  contents <- readFile path
  _ <- evaluate (length contents)
  pure $ parseMetadata contents

-- | The first file among the paths and its pairs, or 'Nothing' when none of
-- them exists.
loadMetadataFrom :: [FilePath] -> IO (Maybe (FilePath, [(String, String)]))
loadMetadataFrom paths = do
  found <- findMetadataFile paths
  case found of
    Nothing -> pure Nothing
    Just path -> do
      pairs <- readMetadataFile path
      pure $ Just (path, pairs)

-- | One value of this process's @BUILD_METADATA@ ('metadataSearchPaths'), or
-- 'Nothing' when there is no file, no such key, or the file cannot be read.
-- Never throws an 'IOException'.
lookupMetadata :: String -> IO (Maybe String)
lookupMetadata key = do
  result <- try $ metadataSearchPaths >>= lookupMetadataIn key
  pure $ case result of
    Right value -> value
    Left (_ :: IOException) -> Nothing

lookupMetadataIn :: String -> [FilePath] -> IO (Maybe String)
lookupMetadataIn key paths = do
  result <- try (loadMetadataFrom paths)
  pure $ case result of
    Right (Just (_, pairs)) -> lookup key pairs
    Right Nothing -> Nothing
    Left (_ :: IOException) -> Nothing

-- | The @VERSION@ of the first @BUILD_METADATA@ among the paths, or
-- 'unknownVersion' when it cannot be had.
readStratoVersion :: [FilePath] -> IO String
readStratoVersion paths = fromMaybe unknownVersion <$> lookupMetadataIn "VERSION" paths
