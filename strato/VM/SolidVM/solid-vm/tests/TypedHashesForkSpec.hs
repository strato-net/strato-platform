{-# LANGUAGE OverloadedStrings #-}

module TypedHashesForkSpec (spec) where

import BlockApps.Logging (runLogging)
import qualified Blockchain.Data.BlockHeader as Header
import Blockchain.EthConf (ethConf, networkConfig, networkID)
import Blockchain.Forks (forkNotScheduled, typedHashesForkBlock)
import Blockchain.SolidVM.Simple hiding (name)
import Blockchain.Strato.Model.Address (Address)
import Blockchain.VMContext (ContextM, runMemContextM)
import Control.Lens
import Control.Monad (forM_, when)
import Control.Monad.Composable.Base (runEff)
import Control.Monad.IO.Class (liftIO)
import qualified Data.Text as T
import SolidVM.Model.Value (Value (SBool, SIntegral))
import Test.Hspec

runContext :: ContextM a -> IO a
runContext = fmap fst . runEff . runLogging . runMemContextM (const $ pure Nothing) Nothing

activation :: Integer
activation = typedHashesForkBlock (networkID $ networkConfig ethConf)

atHeight :: Integer -> SolidVMTxArgs -> SolidVMTxArgs
atHeight height = argsBlockData %~ (\header -> header {Header.number = height})

deploy :: Integer -> Address -> T.Text -> ContextM ExecResults
deploy height addr source = create $ def & createNewAddress .~ addr & createContractName .~ "Probe"
  & createCode .~ Code source & createArgs %~ atHeight height

invoke :: Address -> T.Text -> ContextM (Maybe Value)
invoke addr name = do
  result <- call $ def & callCodeAddress .~ addr & callFuncName .~ name
    & callArgs %~ atHeight (if activation == forkNotScheduled then 10001 else activation + 1) & callArgs . argsSender .~ (0x1000 :: Address)
  liftIO $ erException result `shouldBe` Nothing
  pure (erReturnVal result)

spec :: Spec
spec = describe "versioned keccak256" $ do
  it "preserves the two legacy ABI encodings in a conditional" $ runContext $ do
    result <- deploy 9999 0x2000 $ T.unlines
      [ "contract Probe {"
      , " function width(string s) internal returns (uint) { return abi.encode(s.length == 0 ? keccak256(\"\") : keccak256(bytes(s))).length; }"
      , " function check() external returns (bool) { return width(\"\") == 128 && width(\"x\") == 96; } }"
      ]
    liftIO $ erException result `shouldBe` Nothing
    checked <- invoke 0x2000 "check"
    liftIO $ checked `shouldBe` Just (SBool True)
  when (activation /= forkNotScheduled) $ do
    it "keeps identical sources distinct through construction, calls and child deployments" $ runContext $ do
      let source = T.unlines
            [ "contract Child { function width() external returns (uint) { return keccak256(\"\").length; } }"
            , "contract Probe { uint public stored; constructor() { stored = keccak256(\"\").length; }"
            , " function width() external returns (uint) { return keccak256(\"\").length; }"
            , " function childWidth() external returns (uint) { Child child = new Child(); return child.width(); } }"
            ]
      forM_ [(activation - 1, 0x2000), (activation, 0x2001)] $ \(height, addr) -> do
        result <- deploy height addr source
        liftIO $ erException result `shouldBe` Nothing
      forM_ [(0x2000, 64), (0x2001, 32), (0x2000, 64)] $ \(addr, width) ->
        forM_ ["stored", "width", "childWidth"] $ \name -> do
          value <- invoke addr name
          liftIO $ value `shouldBe` Just (SIntegral width)
    it "uses the implementation version on a delegatecall" $ runContext $ do
      let source = T.unlines
            [ "contract Probe { uint size;"
            , " function store() external { size = keccak256(\"\").length; }"
            , " function old() external returns (uint) { address(0x2000).delegatecall(\"store\"); return size; }"
            , " function fresh() external returns (uint) { address(0x2001).delegatecall(\"store\"); return size; } }"
            ]
      forM_ [(activation - 1, 0x2000), (activation, 0x2001)] $ \(height, addr) -> do
        result <- deploy height addr source
        liftIO $ erException result `shouldBe` Nothing
      old <- invoke 0x2001 "old"
      fresh <- invoke 0x2000 "fresh"
      liftIO $ (old, fresh) `shouldBe` (Just (SIntegral 64), Just (SIntegral 32))
    it "separates raw and RLP hashing" $ runContext $ do
      result <- deploy activation 0x2000 $ T.unlines
        [ "contract Probe { function check() external returns (bool) {"
        , " return keccak256(\"\") == hex\"c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470\""
        , " && keccak256(bytes(\"\")) == keccak256(\"\")"
        , " && keccak256RLP(bytes(\"\")) == keccak256RLP(\"\")"
        , " && keccak256RLP(\"\") == hex\"56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421\""
        , " && keccak256RLP(\"hello\", \"world\") == hex\"2a4aec41b4652949f203748247b8b6f20f70f24b5a2a94c77eaa5167635186cd\"; } }"
        ]
      liftIO $ erException result `shouldBe` Nothing
      checked <- invoke 0x2000 "check"
      liftIO $ checked `shouldBe` Just (SBool True)
    it "rejects implicit string results, string variables and multiple arguments in new code" $ runContext $ do
      forM_ [("string", "\"\""), ("bytes32", "s"), ("bytes32", "1, 2")] $ \(typ, args) -> do
        result <- deploy activation 0x2000 ("contract Probe { function bad(string s) returns (" <> typ <> ") { return keccak256(" <> args <> "); } }")
        liftIO $ erException result `shouldSatisfy` \failure -> case failure of
          Just (Left TypeError{}) -> True
          _ -> False
