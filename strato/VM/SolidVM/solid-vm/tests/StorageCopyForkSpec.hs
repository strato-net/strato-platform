{-# LANGUAGE OverloadedStrings #-}

module StorageCopyForkSpec (spec) where

import BlockApps.Logging (runLogging)
import qualified Blockchain.Data.BlockHeader as Header
import Blockchain.EthConf (ethConf, networkConfig, networkID)
import Blockchain.Forks
import Blockchain.SolidVM.Simple hiding (name)
import Blockchain.Strato.Model.Address (Address)
import Blockchain.VMContext (ContextM, runMemContextM)
import Control.Lens
import Control.Monad (forM_)
import Control.Monad.Composable.Base (runEff)
import Control.Monad.IO.Class (liftIO)
import qualified Data.Text as T
import SolidVM.Model.Value (Value (SIntegral))
import Test.Hspec

runContext :: ContextM a -> IO a
runContext = fmap fst . runEff . runLogging . runMemContextM (const $ pure Nothing) Nothing

atHeight :: Integer -> SolidVMTxArgs -> SolidVMTxArgs
atHeight height = argsBlockData %~ (\header -> header {Header.number = height})

-- Every probe returns a uint; nothing writes the slots named zero, off, none,
-- empty, first, h or q.b.
probe :: T.Text
probe = T.unlines
  [ "contract Probe {"
  , "  enum E { A, B }"
  , "  struct S { uint a; uint b; }"
  , "  struct L { uint a; uint[] xs; }"
  , "  uint a; uint zero; uint four;"
  , "  bool on; bool off; address who; address none; string word; string empty;"
  , "  E e; E first; bytes32 h;"
  , "  S p; S q; L l; L k;"
  , "  mapping(uint => uint) m;"
  , "  uint[] arr; uint[] arr2;"
  , "  function scalar() returns (uint) { a = 5; a = zero; return a; }"
  , "  function local() returns (uint) { uint x = zero; zero = 9; return x; }"
  , "  function mapped() returns (uint) { m[1] = 7; m[1] = m[2]; return m[1]; }"
  , "  function boolean() returns (uint) { on = true; on = off; return on ? 1 : 0; }"
  , "  function addr() returns (uint) { who = address(0x1234); who = none; return who == address(0) ? 0 : 1; }"
  , "  function text() returns (uint) { word = \"hi\"; word = empty; return word == \"hi\" ? 1 : 0; }"
  , "  function enumeration() returns (uint) { e = E.B; e = first; return e == E.A ? 0 : 1; }"
  , "  function zeroBytes() returns (uint) { return h == bytes32(0) ? 1 : 0; }"
  , "  function structZeroField() returns (uint) { p.a = 1; p.b = 2; q.a = 3; p = q; return p.a * 10 + p.b; }"
  , "  function structNested() returns (uint) { l.a = 1; l.xs.push(8); k.a = 2; k.xs.push(3); k.xs.push(4); l = k; return l.a * 100 + l.xs.length * 10 + l.xs[0]; }"
  , "  function written() returns (uint) { four = 4; a = four; return a; }"
  , "  function arrayCopy() returns (uint) { arr.push(1); arr.push(2); arr2 = arr; return arr2.length * 10 + arr2[1]; }"
  , "}"
  ]

returned :: ExecResults -> Maybe Integer
returned result = case erReturnVal result of
  Just (SIntegral n) -> Just n
  _ -> Nothing

-- What each probe returns after activation, and before it.
cases :: [(String, T.Text, Integer, Integer)]
cases =
  [ ("a zero scalar copied over a written one", "scalar", 0, 5)
  , ("a local initialized from a zero slot keeps zero when the slot changes", "local", 0, 9)
  , ("a zero mapping value copied over a written one", "mapped", 0, 7)
  , ("a false bool copied over true", "boolean", 0, 1)
  , ("a zero address copied over a written one", "addr", 0, 1)
  , ("an empty string copied over a written one", "text", 0, 1)
  , ("an enum's first value copied over another", "enumeration", 0, 1)
  , ("an unwritten bytes32 equals bytes32(0)", "zeroBytes", 1, 0)
  , ("a storage struct copied with a zero field", "structZeroField", 30, 12)
  , ("a storage struct copied with an array field", "structNested", 223, 118)
  , ("a written scalar copied", "written", 4, 4)
  , ("a storage array copied", "arrayCopy", 22, 22)
  ]

spec :: Spec
spec = describe "storage-copy activation" $ do
  it "schedules the public networks and activates new networks at genesis" $ do
    storageCopyForkBlock heliumNetworkID `shouldBe` 1300000
    storageCopyForkBlock upquarkNetworkID `shouldBe` 1200000
    storageCopyForkBlock 7381244120123405172 `shouldBe` 10000
    storageCopyForkBlock 42 `shouldBe` 0

  -- Run in separate processes with STRATO_CONF for each network.
  let activation = storageCopyForkBlock (networkID $ networkConfig ethConf)
  it "switches exactly at the configured boundary" $ do
    isStorageCopyForkActive (activation - 1) `shouldBe` False
    isStorageCopyForkActive activation `shouldBe` True

  let boundaries = [("before", activation - 1, False), ("at", activation, True), ("after", activation + 1, True)]
  forM_ (filter (\(_, height, _) -> height >= 0) boundaries) $ \(label, height, active) ->
    forM_ cases $ \(description, function, fixed, broken) ->
      it (label ++ ": " ++ description) $ runContext $ do
        created <- create $ def & createNewAddress .~ 0x2000 & createContractName .~ "Probe"
          & createCode .~ Code probe & createArgs %~ atHeight height
        result <- call $ def & callCodeAddress .~ 0x2000 & callFuncName .~ function
          & callArgs %~ atHeight height & callArgs . argsSender .~ (0x1000 :: Address)
        liftIO $ do
          erException created `shouldBe` Nothing
          erException result `shouldBe` Nothing
          returned result `shouldBe` Just (if active then fixed else broken)
