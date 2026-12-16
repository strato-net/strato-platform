{-# LANGUAGE OverloadedStrings #-}

-- | Golden tests for the shared tx-marshaling helpers: the wallet-wrapping
-- ArgValue maps and the ArgValue → Solidity-literal rendering that both
-- posting and simulation rely on.
module TxMarshalSpec (spec) where

import Bloc.Server.Transaction (walletWrapCall, walletWrapCreate)
import BlockApps.Solidity.ArgValue
import BlockApps.Solidity.Type
import BlockApps.Solidity.Value
import Blockchain.Strato.Model.Address (Address (..))
import qualified Data.Aeson as A
import Data.Either (isLeft)
import qualified Data.Map.Strict as M
import Data.Source.Map (SourceMap (..))
import qualified Data.Vector as V
import Test.Hspec

-- | The largest uint256, the conventional "unlimited" ERC-20 approval.
maxUint256 :: Integer
maxUint256 = 2 ^ (256 :: Int) - 1

spec :: Spec
spec = do
  describe "walletWrapCreate" $
    it "builds the exact User.createContract arg map" $ do
      let src = SourceMap [("a.sol", "contract C { constructor(uint x) {} }")]
      walletWrapCreate "C" src ["42"]
        `shouldBe` M.fromList
          [ ("contractName", ArgString "C"),
            ("contractSrc", ArgString "contract C { constructor(uint x) {} }"),
            ("args", ArgArray $ V.fromList [ArgString "42"])
          ]

  describe "walletWrapCall" $
    it "builds the exact User.callContract arg map" $
      walletWrapCall (Address 0xdeadbeef) "transfer" [ArgString "\"00000000000000000000000000000000deadbeef\"", ArgString "100"]
        `shouldBe` M.fromList
          [ ("contractToCall", ArgString "00000000000000000000000000000000deadbeef"),
            ("functionName", ArgString "transfer"),
            ("args", ArgArray $ V.fromList [ArgString "\"00000000000000000000000000000000deadbeef\"", ArgString "100"])
          ]

  describe "valueToTexts (Solidity literal rendering)" $ do
    it "renders strings quoted and escaped" $
      valueToTexts (SimpleValue . ValueString $ "he said \"hi\\there\"")
        `shouldBe` ["\"he said \\\"hi\\\\there\\\"\""]
    it "renders bools bare" $ do
      valueToTexts (SimpleValue $ ValueBool True) `shouldBe` ["true"]
      valueToTexts (SimpleValue $ ValueBool False) `shouldBe` ["false"]
    it "renders ints bare" $
      valueToTexts (SimpleValue $ valueUInt 255) `shouldBe` ["255"]
    it "renders addresses quoted without 0x" $
      valueToTexts (SimpleValue . ValueAddress $ Address 0xdeadbeef)
        `shouldBe` ["\"00000000000000000000000000000000deadbeef\""]
    it "renders dynamic arrays bracketed" $
      valueToTexts (ValueArrayFixed 2 [SimpleValue $ valueUInt 1, SimpleValue $ valueUInt 2])
        `shouldBe` ["[1,2]"]
    it "flattens variadic values into multiple args" $
      valueToTexts (ValueVariadic [SimpleValue $ valueUInt 1, SimpleValue . ValueString $ "x"])
        `shouldBe` ["1", "\"x\""]

  describe "cast-literal rendering (type-unambiguous args)" $ do
    it "wraps a string whose content the VM would re-type as an address" $
      valueToTexts (SimpleValue $ ValueString "123") `shouldBe` ["string(\"123\")"]
    it "wraps a 0x-prefixed hex string" $
      valueToTexts (SimpleValue $ ValueString "0x123") `shouldBe` ["string(\"0x123\")"]
    it "leaves exactly-40-hex content in the legacy quoted form" $
      valueToTexts (SimpleValue $ ValueString "00000000000000000000000000000000deadbeef")
        `shouldBe` ["\"00000000000000000000000000000000deadbeef\""]
    it "leaves non-address-like strings quoted" $
      valueToTexts (SimpleValue $ ValueString "hello") `shouldBe` ["\"hello\""]
    it "wraps ambiguous strings inside variadic flattening" $
      valueToTexts (ValueVariadic [SimpleValue $ ValueString "123", SimpleValue $ valueUInt 7])
        `shouldBe` ["string(\"123\")", "7"]

  describe "splitCastLiteral" $ do
    it "splits casts into keyword and raw inner text" $ do
      splitCastLiteral "string(\"123\")" `shouldBe` Just ("string", "\"123\"")
      splitCastLiteral "address(\"deadbeef\")" `shouldBe` Just ("address", "\"deadbeef\"")
      splitCastLiteral "uint(5)" `shouldBe` Just ("uint", "5")
    it "rejects non-cast text" $ do
      splitCastLiteral "\"123\"" `shouldBe` Nothing
      splitCastLiteral "stringy(\"x\")" `shouldBe` Nothing
      splitCastLiteral "123" `shouldBe` Nothing
    it "unquoteCastInner unquotes and unescapes" $ do
      unquoteCastInner "\"12\\\"3\"" `shouldBe` Just "12\"3"
      unquoteCastInner "5" `shouldBe` Nothing

  describe "argValueToType on cast literals" $ do
    it "types string casts without shape inference" $
      argValueToType (ArgString "string(\"123\")")
        `shouldBe` (SimpleType TypeString, ArgString "123")
    it "types address casts" $
      argValueToType (ArgString "address(\"0000000000000000000000000000000000000123\")")
        `shouldBe` (SimpleType TypeAddress, ArgString "0000000000000000000000000000000000000123")
    it "requires a quoted inner for string casts" $
      -- an ordinary string value that merely looks like a cast is untouched
      argValueToType (ArgString "string(hello)")
        `shouldBe` (SimpleType TypeString, ArgString "string(hello)")
    it "still infers ints for bare numeric strings (legacy)" $
      argValueToType (ArgString "123") `shouldBe` (SimpleType typeInt, ArgInt 123)

  describe "max uint256 (unlimited approve) is marshaled exactly" $ do
    it "the decimal text is 2^256-1" $
      show maxUint256 `shouldBe` "115792089237316195423570985008687907853269984665640564039457584007913129639935"
    it "infers an exact int from the bare decimal string" $
      argValueToType (ArgString "115792089237316195423570985008687907853269984665640564039457584007913129639935")
        `shouldBe` (SimpleType typeInt, ArgInt maxUint256)
    it "keeps a bare JSON number exact" $
      A.decode "115792089237316195423570985008687907853269984665640564039457584007913129639935"
        `shouldBe` Just (ArgInt maxUint256)
    it "marshals SMD's typed {type: uint256, value: \"<max>\"} argument exactly" $
      case A.eitherDecode "{\"type\":\"uint256\",\"value\":\"115792089237316195423570985008687907853269984665640564039457584007913129639935\"}" of
        Left err -> expectationFailure err
        Right arg -> do
          let (ty, av) = argValueToType arg
          ty `shouldBe` SimpleType (TypeInt False (Just 32))
          argValueToValue Nothing ty av
            `shouldBe` Right (SimpleValue (ValueInt False (Just 32) maxUint256))
          fmap valueToTexts (argValueToValue Nothing ty av)
            `shouldBe` Right ["115792089237316195423570985008687907853269984665640564039457584007913129639935"]
    it "types the uint(<max>) cast literal exactly" $
      argValueToType (ArgString "uint(115792089237316195423570985008687907853269984665640564039457584007913129639935)")
        `shouldBe` (SimpleType typeUInt, ArgInt maxUint256)
    it "parses the decimal string against a declared uint256" $
      argValueToValue Nothing (SimpleType (TypeInt False (Just 32))) (ArgString "115792089237316195423570985008687907853269984665640564039457584007913129639935")
        `shouldBe` Right (SimpleValue (ValueInt False (Just 32) maxUint256))

  describe "numeric-string coercion (client sends big numbers as strings)" $ do
    it "parses an exact big integer string against TypeInt" $
      argValueToValue Nothing (SimpleType (TypeInt False (Just 32))) (ArgString "100000000000596833911916682269")
        `shouldBe` Right (SimpleValue (ValueInt False (Just 32) 100000000000596833911916682269))
    it "parses a high-precision decimal string against TypeDecimal" $
      argValueToValue Nothing (SimpleType TypeDecimal) (ArgString "1.00000000000596833911916682269")
        `shouldBe` Right (SimpleValue (ValueDecimal "1.00000000000596833911916682269"))
    it "rejects a non-numeric string for TypeDecimal" $
      argValueToValue Nothing (SimpleType TypeDecimal) (ArgString "not-a-number")
        `shouldSatisfy` isLeft
    it "round-trips an ambiguous string through re-marshaling" $
      -- inner marshal renders the string arg; the outer variadic re-marshal
      -- (wallet wrapping) must recover the same type and re-emit the cast
      case valueToTexts (SimpleValue $ ValueString "123") of
        [lit] -> do
          let (ty, av) = argValueToType (ArgString lit)
          ty `shouldBe` SimpleType TypeString
          argValueToValue Nothing ty av `shouldBe` Right (SimpleValue $ ValueString "123")
        other -> expectationFailure $ "expected one literal, got " ++ show other
