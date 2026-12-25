-- | Pins the RTS flag sizing to the acceptance table of the 2026-08-28 A/B
-- benchmark round (strato-net/private#94 follow-up; data in
-- vm-runner/replay/results/2026-08-28-rts-flag-ab.md): pool-first nursery
-- sizing, no GC trimmings (-n/-qg1/-qn measured as no-ops). No tier gets an
-- @-M@ heap cap: the 60%-of-RAM cap aborted 8GB nodes mid-sync (2026-09-29);
-- the ≤16GB tiers compact the oldest generation (@-c@) instead.
--
-- Also pins how strato-setup reads @--role@, and which roles may turn
-- monitoring off, run local auth or run Cirrus, and how it reads the image
-- tags from BUILD_METADATA.
module Main (main) where

import Blockchain.Init.BuildMetadata
import Blockchain.Init.Role
import Blockchain.Init.RtsFlags
import Control.Monad (forM_)
import Data.Either (isLeft)
import Data.List (isInfixOf, isPrefixOf)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

main :: IO ()
main = hspec $ do
  describe "vmRunnerRtsFlags" $ do
    it "4+ cores, >16GB: 256MB pool across 4 capabilities, -F1.2, copying GC" $
      vmRunnerRtsFlags 4 32768 `shouldBe` words "-T -N4 -A64m -I2 -F1.2"
    it "caps -N at 4 on many-core machines (serial mutator)" $
      vmRunnerRtsFlags 16 65536 `shouldBe` words "-T -N4 -A64m -I2 -F1.2"
    it "4 cores, 16GB nominal" $
      vmRunnerRtsFlags 4 16384
        `shouldBe` words "-T -N4 -A64m -I2 -F1.5 -c"
    it "4 cores, real-world 16GB box reporting less than nominal" $
      vmRunnerRtsFlags 4 15975
        `shouldBe` words "-T -N4 -A64m -I2 -F1.5 -c"
    it "2 cores, real-world 8GB: one capability owns the whole 128MB pool" $
      vmRunnerRtsFlags 2 7987
        `shouldBe` words "-T -N1 -A128m -I2 -F1.5 -c"
    it "cgroup-limited container: 2 CPUs, 8GB memory.max" $
      vmRunnerRtsFlags 2 8192
        `shouldBe` words "-T -N1 -A128m -I2 -F1.5 -c"
    it "3 cores, 8GB" $
      vmRunnerRtsFlags 3 8192
        `shouldBe` words "-T -N2 -A64m -I2 -F1.5 -c"
    it "4 cores, 8GB: least-validated cell (32MB per-cap nursery)" $
      vmRunnerRtsFlags 4 8192
        `shouldBe` words "-T -N4 -A32m -I2 -F1.5 -c"
    it "1 core, 4GB: snapshot-only tier" $
      vmRunnerRtsFlags 1 4096
        `shouldBe` words "-T -N1 -A64m -I2 -F1.5 -c"
    it "never emits a heap cap on any tier (an uncapped heap swaps instead of aborting)" $
      forM_ [(c, m) | c <- [1, 2, 3, 4, 16], m <- [2048, 4096, 7933, 8192, 15975, 16384, 32768]] $
        \(cores, memMB) ->
          filter ("-M" `isPrefixOf`) (vmRunnerRtsFlags cores memMB ++ sequencerRtsFlags cores memMB)
            `shouldBe` []

  describe "sequencerRtsFlags" $ do
    it "4+ cores, >16GB" $
      sequencerRtsFlags 8 32768 `shouldBe` words "-T -N2 -A128m -I2"
    it "4 cores, 16GB (nominal and real-world)" $ do
      sequencerRtsFlags 4 16384 `shouldBe` words "-T -N2 -A64m -I2"
      sequencerRtsFlags 4 15975 `shouldBe` words "-T -N2 -A64m -I2"
    it "2 cores, real-world 8GB" $
      sequencerRtsFlags 2 7987 `shouldBe` words "-T -N1 -A64m -I2"
    it "3 cores, 8GB: single capability below 4 cores" $
      sequencerRtsFlags 3 8192 `shouldBe` words "-T -N1 -A64m -I2"
    it "1 core, 4GB" $
      sequencerRtsFlags 1 4096 `shouldBe` words "-T -N1 -A32m -I2"

  describe "renderRtsFlags" $
    it "wraps flags in +RTS/-RTS" $
      renderRtsFlags (words "-T -N2") `shouldBe` "+RTS -T -N2 -RTS"

  describe "parseCgroupCpuMax" $ do
    it "limited: ceil(quota/period)" $
      parseCgroupCpuMax "150000 100000\n" `shouldBe` Just 2
    it "unlimited: 'max <period>'" $
      parseCgroupCpuMax "max 100000\n" `shouldBe` Nothing
    it "garbage" $
      parseCgroupCpuMax "" `shouldBe` Nothing

  describe "parseCgroupMemoryMax" $ do
    it "limited: bytes to MB" $
      parseCgroupMemoryMax "8589934592\n" `shouldBe` Just 8192
    it "unlimited: 'max'" $
      parseCgroupMemoryMax "max\n" `shouldBe` Nothing

  describe "parseMemInfoMB" $ do
    it "reads MemTotal in kB" $
      parseMemInfoMB "MemTotal:       16384000 kB\nMemFree:  123 kB\n"
        `shouldBe` Just 16000
    it "garbage" $
      parseMemInfoMB "no meminfo here" `shouldBe` Nothing

  describe "parseRole" $ do
    it "--role names one of the five roles, case-insensitively" $ do
      parseRole "node" `shouldBe` Right RoleNode
      parseRole "core" `shouldBe` Right RoleCore
      parseRole "api" `shouldBe` Right RoleApi
      parseRole "api-node" `shouldBe` Right RoleApiNode
      parseRole "API-Node" `shouldBe` Right RoleApiNode
      parseRole "validator" `shouldBe` Right RoleValidator
    it "rejects an unknown --role" $ do
      parseRole "lite" `shouldSatisfy` isLeft
      parseRole "" `shouldSatisfy` isLeft

  describe "roleRunsLocalAuth" $
    it "a node or an api-node may run the local identity provider and Vault" $
      filter roleRunsLocalAuth [RoleNode, RoleCore, RoleApi, RoleValidator, RoleApiNode]
        `shouldBe` [RoleNode, RoleApiNode]

  describe "roleAllowsMonitoringOff" $
    it "only an api-node may drop prometheus and apex (--monitoring=false)" $
      filter roleAllowsMonitoringOff [RoleNode, RoleCore, RoleApi, RoleValidator, RoleApiNode]
        `shouldBe` [RoleApiNode]

  describe "roleRunsCirrus" $
    it "every role but a validator runs Cirrus (slipstream, vmevents, the state mirror); the SQL block index is not a role choice" $
      filter roleRunsCirrus [RoleNode, RoleCore, RoleApi, RoleValidator, RoleApiNode]
        `shouldBe` [RoleNode, RoleCore, RoleApi, RoleApiNode]

  describe "loadBuildMetadataFrom" $ do
    let complete = unlines
          [ "VERSION=19.18-82b05c4", "HASH_STRATO=2d078c5f5773", "HASH_APP_BACKEND=fa2c29d1c731"
          , "HASH_APP_UI=853c37361e4d", "HASH_SMD=67c140726ed2", "HASH_APEX=a242eaa4d36a"
          , "HASH_POSTGREST=6c6a6fbc18c8", "HASH_POSTGRES=30b571de02dc", "HASH_NGINX=826d35746fe5"
          , "HASH_PROMETHEUS=388f227bed62", "HASH_LOCAL_AUTH=ce34c8394f45" ]
    it "reads every value from the first file found" $
      withSystemTempDirectory "strato-init" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
        writeFile file complete
        loadBuildMetadataFrom [dir </> "missing", file] `shouldReturn` Right BuildMetadata
          { version = "19.18-82b05c4", hashStrato = "2d078c5f5773", hashAppBackend = "fa2c29d1c731"
          , hashAppUi = "853c37361e4d", hashSmd = "67c140726ed2", hashApex = "a242eaa4d36a"
          , hashPostgrest = "6c6a6fbc18c8", hashPostgres = "30b571de02dc", hashNginx = "826d35746fe5"
          , hashPrometheus = "388f227bed62", hashLocalAuth = "ce34c8394f45" }
    it "refuses a file without a key, naming the key, the file and the paths searched" $
      withSystemTempDirectory "strato-init" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
            searched = [dir </> "missing", file]
        writeFile file $ unlines $ filter (not . ("HASH_APEX=" `isPrefixOf`)) $ lines complete
        result <- loadBuildMetadataFrom searched
        case result of
          Right _ -> expectationFailure "loaded metadata without HASH_APEX"
          Left err -> forM_ ("HASH_APEX" : file : searched) $ \s -> err `shouldSatisfy` (s `isInfixOf`)
    it "counts an empty value as missing" $
      withSystemTempDirectory "strato-init" $ \dir -> do
        let file = dir </> "BUILD_METADATA"
            blank l = if "HASH_STRATO=" `isPrefixOf` l then "HASH_STRATO=" else l
        writeFile file $ unlines $ map blank $ lines complete
        result <- loadBuildMetadataFrom [file]
        either id show result `shouldSatisfy` ("has no (or an empty) HASH_STRATO " `isInfixOf`)
    it "refuses when no file exists, naming the paths searched" $
      withSystemTempDirectory "strato-init" $ \dir -> do
        let searched = [dir </> "one", dir </> "two"]
        result <- loadBuildMetadataFrom searched
        case result of
          Right _ -> expectationFailure "loaded metadata from no file"
          Left err -> forM_ ("VERSION" : searched) $ \s -> err `shouldSatisfy` (s `isInfixOf`)
