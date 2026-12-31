-- | The run-time BUILD_METADATA reader: the parser, the search order
-- (@$STRATO_BUILD_METADATA@ first), and the @unknown@ fallback that keeps p2p
-- and JSON-RPC running without the file.
module Main (main) where

import Strato.Version (stratoVersion, stratoVersionTag)
import Strato.Version.Metadata
import System.Directory (createDirectory, withCurrentDirectory)
import System.Environment (setEnv, unsetEnv)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

sample :: String
sample =
  unlines
    [ "VERSION=19.18-82b05c4"
    , "HASH_STRATO=2d078c5f5773"
    , "HASH_APEX=a242eaa4d36a"
    ]

main :: IO ()
main = hspec $ do
  describe "parseMetadata" $ do
    it "reads KEY=VALUE lines in order" $
      parseMetadata sample
        `shouldBe` [ ("VERSION", "19.18-82b05c4")
                   , ("HASH_STRATO", "2d078c5f5773")
                   , ("HASH_APEX", "a242eaa4d36a")
                   ]
    it "skips lines without '=' and keeps later '=' in the value" $
      parseMetadata "garbage\n\nKEY=a=b\nEMPTY=\n"
        `shouldBe` [("KEY", "a=b"), ("EMPTY", "")]

  describe "metadataCandidates" $ do
    it "searches $STRATO_BUILD_METADATA, /etc/strato, <exe>/../share/strato, then ~/.local/share/strato" $
      metadataCandidates (Just "/tmp/md") "/opt/strato/bin/strato-setup" (Just "/home/u")
        `shouldBe` [ "/tmp/md"
                   , "/etc/strato/BUILD_METADATA"
                   , "/opt/strato/bin/../share/strato/BUILD_METADATA"
                   , "/home/u/.local/share/strato/BUILD_METADATA"
                   ]
    it "leaves out an unset or empty override and HOME" $ do
      metadataCandidates Nothing "/usr/local/bin/strato-p2p" Nothing
        `shouldBe` ["/etc/strato/BUILD_METADATA", "/usr/local/bin/../share/strato/BUILD_METADATA"]
      metadataCandidates (Just "") "/usr/local/bin/strato-p2p" (Just "")
        `shouldBe` ["/etc/strato/BUILD_METADATA", "/usr/local/bin/../share/strato/BUILD_METADATA"]

  describe "findMetadataFile / loadMetadataFrom" $ do
    it "takes the first path that is an existing file" $
      withSystemTempDirectory "strato-version" $ \dir -> do
        let first = dir </> "first"
            second = dir </> "second"
        createDirectory (dir </> "a-directory")
        writeFile first "VERSION=one\n"
        writeFile second "VERSION=two\n"
        findMetadataFile [dir </> "missing", dir </> "a-directory", second, first]
          `shouldReturn` Just second
        loadMetadataFrom [dir </> "missing", first, second]
          `shouldReturn` Just (first, [("VERSION", "one")])
    it "finds nothing when no path exists" $
      withSystemTempDirectory "strato-version" $ \dir ->
        loadMetadataFrom [dir </> "missing"] `shouldReturn` Nothing

  describe "metadataSearchPaths" $ do
    it "puts $STRATO_BUILD_METADATA first, made absolute" $
      withSystemTempDirectory "strato-version" $ \dir -> withCurrentDirectory dir $ do
        setEnv metadataEnvVar "relative/BUILD_METADATA"
        paths <- metadataSearchPaths
        unsetEnv metadataEnvVar
        take 2 paths `shouldBe` [dir </> "relative/BUILD_METADATA", "/etc/strato/BUILD_METADATA"]
    it "lookupMetadata reads the file $STRATO_BUILD_METADATA names, ahead of any installed one" $
      withSystemTempDirectory "strato-version" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
        writeFile file sample
        setEnv metadataEnvVar file
        apex <- lookupMetadata "HASH_APEX"
        missing <- lookupMetadata "HASH_NOPE"
        unsetEnv metadataEnvVar
        apex `shouldBe` Just "a242eaa4d36a"
        missing `shouldBe` Nothing

  describe "readStratoVersion" $ do
    it "returns VERSION from the first file found" $
      withSystemTempDirectory "strato-version" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
        writeFile file sample
        readStratoVersion [dir </> "missing", file] `shouldReturn` "19.18-82b05c4"
    it "falls back to unknown when no file exists" $
      withSystemTempDirectory "strato-version" $ \dir ->
        readStratoVersion [dir </> "missing"] `shouldReturn` "unknown"
    it "falls back to unknown when the file has no VERSION" $
      withSystemTempDirectory "strato-version" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
        writeFile file "HASH_STRATO=2d078c5f5773\n"
        readStratoVersion [file] `shouldReturn` "unknown"

  describe "stratoVersion" $
    it "is the VERSION of the BUILD_METADATA found at first use" $
      withSystemTempDirectory "strato-version" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
        writeFile file sample
        setEnv metadataEnvVar file
        -- Forced while the variable is set: the CAF reads the file once.
        length stratoVersionTag `seq` unsetEnv metadataEnvVar
        stratoVersionTag `shouldBe` "19.18-82b05c4"
        stratoVersion `shouldBe` stratoVersionTag
