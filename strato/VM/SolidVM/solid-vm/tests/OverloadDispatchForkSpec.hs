{-# LANGUAGE OverloadedStrings #-}

module OverloadDispatchForkSpec (spec) where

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
import Data.Maybe (isJust)
import qualified Data.Text as T
import SolidVM.Model.Value (Value (SIntegral))
import Test.Hspec

runContext :: ContextM a -> IO a
runContext = fmap fst . runEff . runLogging . runMemContextM (const $ pure Nothing) Nothing

atHeight :: Integer -> SolidVMTxArgs -> SolidVMTxArgs
atHeight height = argsBlockData %~ (\header -> header {Header.number = height})

-- Token's two burns, the owner-only one declared first, and a private
-- overload declared before a public one.
probe :: T.Text
probe = T.unlines
  [ "contract Probe {"
  , "  address owner; uint public held; uint public hits;"
  , "  constructor() { owner = address(0x9999); held = 10; hits = 1; }"
  , "  modifier onlyOwner() { require(msg.sender == owner, \"not owner\"); _; }"
  , "  function burn(address from, uint amount) external onlyOwner { held -= amount; }"
  , "  function burn(uint amount) external { held -= amount; }"
  , "  function poke(uint a, uint b) private { hits = a + b; }"
  , "  function poke(uint a) public { hits = a; }"
  , "}"
  ]

spec :: Spec
spec = describe "overload dispatch activation" $ do
  it "schedules the public networks and activates new networks at genesis" $ do
    overloadDispatchForkBlock heliumNetworkID `shouldBe` 1300000
    overloadDispatchForkBlock upquarkNetworkID `shouldBe` 1200000
    overloadDispatchForkBlock 7381244120123405172 `shouldBe` 10000
    overloadDispatchForkBlock 42 `shouldBe` 0

  -- Run in separate processes with STRATO_CONF for each network. Helium is
  -- also checked at the block that holds such a call.
  let activation = overloadDispatchForkBlock (networkID $ networkConfig ethConf)
      historical = [("at block 1259235", 1259235, False) | activation > 1259235]
      boundaries = filter (\(_, height, _) -> height >= 0) [("before", activation - 1, False), ("at", activation, True)]
      heights = historical ++ boundaries
  forM_ heights $ \(label, height, forked) -> do
    let run name args = call $ def & callCodeAddress .~ 0x2000 & callFuncName .~ name
          & callArgs %~ atHeight height & callArgs . argsSender .~ (0x1000 :: Address) & callArgs . argsArgs .~ args
        deploy = do
          result <- create $ def & createNewAddress .~ 0x2000 & createContractName .~ "Probe"
            & createCode .~ Code probe & createArgs %~ atHeight height
          liftIO $ erException result `shouldBe` Nothing
        stored name = erReturnVal <$> run name []

    it (label ++ ": a direct call to an overloaded name") $ runContext $ do
      deploy
      result <- run "burn" ["4"]
      held <- stored "held"
      liftIO $ do
        isJust (erException result) `shouldBe` not forked
        held `shouldBe` Just (SIntegral $ if forked then 6 else 10)

    it (label ++ ": a direct call whose first function is private") $ runContext $ do
      deploy
      result <- run "poke" ["3"]
      hits <- stored "hits"
      liftIO $ do
        isJust (erException result) `shouldBe` not forked
        hits `shouldBe` Just (SIntegral $ if forked then 3 else 1)
