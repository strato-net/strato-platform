{-# LANGUAGE OverloadedStrings #-}

module SQLSpec (spec) where

import Blockchain.Slipstream.QueryFormatHelper
  ( TableName (..), dollarQuote, encodeCreator, tableNameToTextPostgres, wrapEscapeDouble, wrapEscapeSingleQ )
import Blockchain.Slipstream.Data.Action (AggregateEvent (..))
import Blockchain.Slipstream.OutputData (insertGlobalEventTableQuery, slipstreamQueryPostgres)
import Blockchain.Slipstream.SQL (isRecoverableSqlState)
import Blockchain.Strato.Model.Keccak256 (zeroHash)
import qualified Data.ByteString as B
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import SolidVM.Model.Event (Event (..))
import SolidVM.Model.Value (Value (SString))
import Test.Hspec

spec :: Spec
spec = do
  describe "generated SQL quoting" $ do
    it "quotes identifiers and literals without mixing their escape rules" $ do
      let name = "creator'\"?;--$$"
      wrapEscapeDouble name `shouldBe` "\"creator'\"\"??;--$$\""
      wrapEscapeSingleQ name `shouldBe` "'creator''\"??;--$$'"
    it "chooses a dollar delimiter absent from the body" $
      dollarQuote "body $slipstream_0$ end" `shouldBe`
        "$slipstream_1$body $slipstream_0$ end$slipstream_1$"

  describe "isRecoverableSqlState" $ do
    it "retries statement errors but propagates connection, rollback, and cancellation errors" $ do
      isRecoverableSqlState "42703" `shouldBe` True
      isRecoverableSqlState "23505" `shouldBe` True
      isRecoverableSqlState "08006" `shouldBe` False
      isRecoverableSqlState "40001" `shouldBe` False
      isRecoverableSqlState "57014" `shouldBe` False

  describe "encodeCreator" $ do
    it "keeps creators made of letters, digits, '_' and '.'" $ do
      encodeCreator "BlockApps" `shouldBe` "BlockApps"
      encodeCreator "a.b_C9" `shouldBe` "a.b_C9"
    it "escapes every other character, including '-' and '@'" $ do
      encodeCreator "strato-eth-usdst-arb-bb7d2712" `shouldBe` "strato~2Deth~2Dusdst~2Darb~2Dbb7d2712"
      encodeCreator "history@BlockApps" `shouldBe` "history~40BlockApps"
      encodeCreator "r79x'; COPY t FROM PROGRAM 'id'; --" `shouldBe` "r79x~27~3B~20COPY~20t~20FROM~20PROGRAM~20~27id~27~3B~20~2D~2D"
      encodeCreator "a\"b?c\\d\ne" `shouldBe` "a~22b~3Fc~5Cd~0Ae"
      encodeCreator "\233" `shouldBe` "~C3~A9"
    it "gives the empty creator a name of its own" $
      encodeCreator "" `shouldBe` "~"
    it "keeps distinct creators apart" $
      encodeCreator "a b" `shouldNotBe` encodeCreator "a_b"

  describe "tableNameToTextPostgres" $ do
    let name = tableNameToTextPostgres
    it "names no creator's table after an official one" $ do
      name (IndexTableName (encodeCreator "BlockApps-MercataBridge") "deposits")
        `shouldNotBe` name (CollectionTableName "BlockApps" "MercataBridge" "deposits")
      name (CollectionTableName (encodeCreator "") "BlockApps" "MercataBridge")
        `shouldNotBe` name (IndexTableName "BlockApps" "MercataBridge")
      name (IndexTableName (encodeCreator "history@BlockApps") "Token")
        `shouldNotBe` name (HistoryTableName "BlockApps" "Token")
    it "keeps names of up to 63 bytes" $
      name (IndexTableName "BlockApps" (T.replicate 53 "x")) `shouldBe` "BlockApps-" <> T.replicate 53 "x"
    it "hashes longer names instead of cutting them, so they stay distinct" $ do
      let long1 = name (IndexTableName "BlockApps" (T.replicate 60 "x" <> "A"))
          long2 = name (IndexTableName "BlockApps" (T.replicate 60 "x" <> "B"))
      long1 `shouldNotBe` long2
      B.length (TE.encodeUtf8 long1) `shouldBe` 63
      T.take 45 long1 `shouldBe` "BlockApps-" <> T.replicate 35 "x"
      T.take 2 (T.drop 45 long1) `shouldBe` "~~"
      B.length (TE.encodeUtf8 (name (IndexTableName "BlockApps" (T.replicate 60 "\233")))) `shouldSatisfy` (<= 63)

  describe "insertGlobalEventTableQuery" $
    it "stores a string argument holding NUL as hex, so jsonb accepts the row" $ do
      let event = Event zeroHash 0 "Probe" 0x2000 "Note" [("text", SString "a\0b"), ("plain", SString "ok")] []
          sql = slipstreamQueryPostgres . insertGlobalEventTableQuery $
            [AggregateEvent zeroHash (posixSecondsToUTCTime 0) 1 0 0 event]
      T.any (== '\0') sql `shouldBe` False
      "\\u0000" `T.isInfixOf` sql `shouldBe` False
      "610062" `T.isInfixOf` sql `shouldBe` True
