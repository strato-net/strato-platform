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
  [ "function choose(bool flag) returns (uint) { return 7; }"
  , "function helper() returns (uint) { return choose(true); }"
  , "contract Probe {"
  , "  address owner; uint public held; uint public hits;"
  , "  constructor() { owner = address(0x9999); held = 10; hits = 1; }"
  , "  modifier onlyOwner() { require(msg.sender == owner, \"not owner\"); _; }"
  , "  function burn(address from, uint amount) external onlyOwner { held -= amount; }"
  , "  function burn(uint amount) external { held -= amount; }"
  , "  function poke(uint a, uint b) private { hits = a + b; }"
  , "  function poke(uint a) public { hits = a; }"
  , "  function pick(uint n) public returns (uint) { return n + 1; }"
  , "  function pick(bool b) public returns (uint) { return b ? 20 : 30; }"
  , "  function both() public returns (uint) { return pick(2) + pick(true); }"
  , "  function sign(int n) public returns (uint) { return 1; }"
  , "  function sign(uint n) public returns (uint) { return 2; }"
  , "  function choose(uint8 n) public returns (uint) { return n; }"
  , "  function choose(bool flag) public returns (uint) { return 2; }"
  , "  function widths() public returns (uint) { return choose(uint256(300)) + choose(1 ** 257); }"
  , "  function scopes() public returns (uint) { return choose(true) + helper(); }"
  , "  function negatives() public returns (uint) { return sign(-6 / 2) + sign((-2) ** 257); }"
  , "  function lengths() public returns (uint) {"
  , "    string s = \"abc\"; bytes b = bytes(s); uint[] memory a = new uint[](2);"
  , "    return sign(s.length) + sign(b.length) + sign(a.length) + sign(int(s.length));"
  , "  }"
  , "}"
  ]

spec :: Spec
spec = describe "overload dispatch activation" $ do
  it "schedules the public networks and activates new networks at genesis" $ do
    overloadDispatchForkBlock heliumNetworkID `shouldBe` 1300000
    overloadDispatchForkBlock upquarkNetworkID `shouldBe` 1200000
    overloadDispatchForkBlock 7381244120123405172 `shouldBe` 10000
    overloadDispatchForkBlock 42 `shouldBe` 0

  let reject source = runContext $ do
        result <- create $ def & createNewAddress .~ 0x2000 & createContractName .~ "Probe" & createCode .~ Code source
        liftIO $ isJust (erException result) `shouldBe` True

  it "rejects overloads differing only in integer width" $
    reject "contract Probe { function f(uint8 a) public {} function f(uint16 b) public {} }"

  it "does not fall back to a hidden file function when the argument count differs" $
    reject "function f() {} contract Probe { function f(bool b) public {} function g() public { f(); } }"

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

    it (label ++ ": internal calls select overloads with equal argument counts") $ runContext $ do
      deploy
      result <- run "both" []
      liftIO $ erReturnVal result `shouldBe` Just (SIntegral 23)

    it (label ++ ": integer widths do not restrict overloads") $ runContext $ do
      deploy
      result <- run "widths" []
      liftIO $ erReturnVal result `shouldBe` Just (SIntegral 301)

    it (label ++ ": contract and file functions resolve names in their own scope") $ runContext $ do
      deploy
      result <- run "scopes" []
      liftIO $ erReturnVal result `shouldBe` Just (SIntegral 9)

    it (label ++ ": negative constant expressions select the signed overload") $ runContext $ do
      deploy
      result <- run "negatives" []
      liftIO $ erReturnVal result `shouldBe` Just (SIntegral 2)

    it (label ++ ": lengths are unsigned and an explicit signed cast is preserved") $ runContext $ do
      deploy
      result <- run "lengths" []
      liftIO $ erReturnVal result `shouldBe` Just (SIntegral 7)

    it (label ++ ": an integer literal matching both signed and unsigned is ambiguous") $ runContext $ do
      deploy
      result <- run "sign" ["10"]
      liftIO $ isJust (erException result) `shouldBe` True

    it (label ++ ": an external call selects the same-arity overload after activation") $ runContext $ do
      deploy
      result <- run "pick" ["true"]
      liftIO $ if forked
        then erReturnVal result `shouldBe` Just (SIntegral 20)
        else isJust (erException result) `shouldBe` True
