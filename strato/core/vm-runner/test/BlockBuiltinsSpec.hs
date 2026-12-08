{-# LANGUAGE OverloadedStrings #-}

module BlockBuiltinsSpec (spec) where

import BlockApps.Logging (runLogging)
import Blockchain.Data.BlockHeader (BlockHeader (..))
import Blockchain.SolidVM.Simple
import Blockchain.VMContext (ContextM, runMemContextM)
import Control.Lens
import Control.Monad.Composable.Base (runEff)
import Control.Monad.IO.Class (liftIO)
import qualified Data.Text as T
import Test.Hspec

runContext :: ContextM a -> IO a
runContext = fmap fst . runEff . runLogging . runMemContextM (const $ pure Nothing) Nothing

spec :: Spec
spec = describe "block builtins" $
  -- Live chains have version-3 headers, which have neither field.
  it "reads block.difficulty and block.gaslimit under a version-3 header" $ runContext $ do
    let v1 = (def :: SolidVMTxArgs) ^. argsBlockData
        v3 =
          BlockHeaderV3
            { parentHash = parentHash v1,
              stateRoot = stateRoot v1,
              transactionsRoot = transactionsRoot v1,
              receiptsRoot = receiptsRoot v1,
              logsBloom = logsBloom v1,
              number = number v1,
              timestamp = timestamp v1,
              extraData = extraData v1,
              currentValidators = [],
              newValidators = [],
              removedValidators = [],
              proposalRound = 0,
              currentStakes = [],
              stakeUpdates = [],
              proposalSignature = Nothing,
              signatures = []
            }
    deployed <- create $ def & createNewAddress .~ 0x2000 & createContractName .~ "Probe"
      & createArgs . argsBlockData .~ v3
      & createCode .~ Code (T.unlines
          [ "contract Probe {"
          , "  constructor() { require(block.difficulty == 1 && block.gaslimit > 0, \"block builtins\"); }"
          , "}"
          ])
    liftIO $ erException deployed `shouldBe` Nothing
