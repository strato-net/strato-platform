{-# LANGUAGE TemplateHaskell #-}

module Strato.Version.TH (getVersionValue) where

import Language.Haskell.TH
import Language.Haskell.TH.Syntax (addDependentFile)
import System.Directory (doesFileExist)
import System.Process (readProcess)
import Control.Exception (try, SomeException)
import Data.Char (isSpace)
import Data.List (dropWhileEnd, isPrefixOf)

getGitRoot :: Q FilePath
getGitRoot = runIO $ do
  result <- try $ readProcess "git" ["rev-parse", "--show-toplevel"] "" :: IO (Either SomeException String)
  case result of
    Right r -> return $ takeWhile (/= '\n') r
    Left _ -> error "Not in a git repository"

-- BUILD_METADATA is git-ignored and written by `make generate-version-file`
-- before every make-driven Haskell build. A direct `stack build` on a fresh
-- clone has no such file: an empty one is created so the dependency below is
-- recorded and a later `make` that fills it in forces a recompile. An empty
-- (or uncreatable) file gives Nothing here (see 'fallbackValue').
readBuildMetadata :: FilePath -> Q (Maybe [(String, String)])
readBuildMetadata gitRoot = do
  let versionFile = gitRoot ++ "/BUILD_METADATA"
  exists <- runIO $ do
    found <- doesFileExist versionFile
    if found
      then return True
      else either (const False) (const True)
             <$> (try (writeFile versionFile "") :: IO (Either SomeException ()))
  if exists
    then do
      addDependentFile versionFile
      contents <- runIO $ readFile versionFile
      return $ if all isSpace contents then Nothing else Just $ parseVersionFile contents
    else return Nothing

parseVersionFile :: String -> [(String, String)]
parseVersionFile contents =
  [ (key, value)
  | line <- lines contents
  , let (key, rest) = break (== '=') line
  , not (null rest)
  , let value = drop 1 rest
  ]

-- Values used when BUILD_METADATA is absent or empty: VERSION is the root
-- VERSION file plus "-dev" and every HASH_* key is "dev". No images are tagged
-- with these, so strato-setup from such a build cannot pull matching images,
-- the same as with a stale BUILD_METADATA. Run `make` for real tags.
fallbackValue :: FilePath -> String -> Q String
fallbackValue gitRoot "VERSION" = do
  let versionFile = gitRoot ++ "/VERSION"
  addDependentFile versionFile
  contents <- runIO $ readFile versionFile
  return $ dropWhileEnd isSpace (dropWhile isSpace contents) ++ "-dev"
fallbackValue _ key
  | "HASH_" `isPrefixOf` key = return "dev"
  | otherwise = error $ "Key has no fallback without BUILD_METADATA: " ++ key

getVersionValue :: String -> Q Exp
getVersionValue key = do
  gitRoot <- getGitRoot
  metadata <- readBuildMetadata gitRoot
  case metadata of
    Just pairs -> case lookup key pairs of
      Just v -> litE $ stringL v
      Nothing -> error $ "Key not found in BUILD_METADATA: " ++ key
    Nothing -> litE . stringL =<< fallbackValue gitRoot key
