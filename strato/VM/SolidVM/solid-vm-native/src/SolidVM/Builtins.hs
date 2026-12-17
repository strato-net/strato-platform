{-# LANGUAGE GADTs, OverloadedStrings, LambdaCase, CPP, RankNTypes, DataKinds, TypeOperators #-}
-- Builtins are ordinary actions. Selection happens while compiling the call.
module SolidVM.Builtins where

import Blockchain.SolidVM.SM (SM)
import Blockchain.Forks (heliumNetworkID)
import Text.Format (format)
import Blockchain.Data.RLP (rlpEncode)
import qualified Blockchain.SolidVM.Exception as E
import Blockchain.Strato.Model.Address (Address (..))
import Control.Exception (throwIO)
import Control.Monad.Reader
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.Decimal
import Data.Foldable (toList)
import Data.Sequence (Seq)
import Numeric.Natural (Natural)
import qualified Data.Text as T
import {-# SOURCE #-} qualified SolidVM.Runtime as Runtime
import {-# SOURCE #-} qualified SolidVM.Blockchain as Blockchain
import SolidVM.Core
import SolidVM.Model.Storable (StoragePath)
import SolidVM.Storage (rejectNullStorage)
import qualified Blockchain.SolidVM.Builtins.Operators.Metered as Operators
import qualified Blockchain.SolidVM.Builtins.Casts as Casts
import qualified Blockchain.SolidVM.Builtins.Crypto.Metered as Crypto
import qualified Blockchain.SolidVM.Builtins.Functions.Metered as Metered
import qualified Blockchain.SolidVM.Builtins.Hashing as Hashing
import qualified Blockchain.SolidVM.Builtins.Casts.Metered as MeteredCasts
import qualified Blockchain.SolidVM.Builtins.Operations.Metered as Operations
import qualified Blockchain.SolidVM.Builtins.ABI as ABI
import qualified Blockchain.SolidVM.Builtins.ABI.Values.Metered as MeteredABI

flatten :: [Dyn] -> [Dyn]
flatten ds = map signedInteger $ case reverse ds of
  Dyn TVariadic rest : xs -> reverse xs ++ rest
  _ -> ds
  where
    signedInteger (Dyn TUInt n) = Dyn TInt (toInteger n)
    signedInteger d = d

bad :: T.Text -> [Dyn] -> SM a
bad name ds = liftIO $ throwIO $ E.InvalidArguments (T.unpack name) (format (map showDyn ds))

missingUserCert :: SM a
missingUserCert = liftIO $ throwIO $ E.UnknownVariable "not found" "getUserCert"

invalidLowLevel :: [Dyn] -> SM a
invalidLowLevel ds = liftIO $ throwIO $ E.TypeError "low-level call needs first argument to be a string" (format (map showDyn ds))

modular :: (Integer -> Integer -> Integer -> SM Integer) -> [Dyn] -> SM Dyn
modular op ds = case flatten ds of
  [Dyn TInt a, Dyn TInt b, Dyn TInt c] -> Dyn TInt <$> op a b c
  xs -> bad "modular arithmetic expects three integers" xs

invalidCast :: T.Text -> Ty a -> a -> SM b
invalidCast name t value = liftIO $ throwIO $ E.InvalidArguments (T.unpack name) (format [formatValue t value])

-- Helium did not recognize bytes32() before block 31000.
checkBytes32Cast :: a -> SM a
checkBytes32Cast value = do
  network <- blockChainId
  height <- blockNumber
  if network == heliumNetworkID && height < 31000
    then liftIO $ throwIO $ E.UnknownVariable "getVariableOfName" "bytes32"
    else pure value

-- The interpreter added two distinct unset slots to SNULL, which early Helium could not store.
beforeNullStorage :: SM a -> SM a -> SM a
beforeNullStorage legacy current = do
  height <- blockNumber
  if rejectNullStorage height then legacy else current

addForStorage :: Integral a => Either StoragePath a -> Either StoragePath a -> SM a
addForStorage (Left a) (Left b) | a /= b =
  liftIO $ throwIO $ E.TypeError "non basic solidity type cannot be stored atomically" "SNULL"
addForStorage left right = do
  let number = either (const 0) toInteger
  fromInteger <$> Operators.integerAdd (number left) (number right)

parseInteger :: T.Text -> Integer -> SM Integer
parseInteger value base = MeteredCasts.int (value, base)

integer :: [Dyn] -> SM Dyn
integer ds = fmap (Dyn TInt) $ case flatten ds of
  [Dyn t value] -> integerValue t value
  [Dyn TStr value, Dyn TInt base] -> parseInteger value base
  xs -> bad "integer cast" xs

decimal :: [Dyn] -> SM Dyn
decimal ds = case flatten ds of
  [Dyn t value] -> Dyn TDecimal <$> decimalValue t value
  xs -> bad "decimal cast" xs

address :: [Dyn] -> SM Dyn
address ds = case flatten ds of
  [Dyn t value] -> Dyn TAddr <$> addressValue t value
  xs -> bad "address cast" xs

string :: [Dyn] -> SM Dyn
string ds = fmap (Dyn TStr) $ case flatten ds of
  [Dyn t value] -> stringValue t value
  [Dyn TInt value, Dyn TInt base] -> stringBase value base
  [Dyn TInt value, Dyn TInt base, Dyn TInt width] -> stringWidth value base width
  [Dyn TBytes value, Dyn TStr encoding] -> stringEncoding value encoding
  xs -> bad "string cast" xs

encode :: Bool -> [Dyn] -> SM Dyn
encode packed ds = do
  let values = flatten ds
  Operations.invokeSized values $ Dyn TBytes <$> Runtime.encodeArguments packed values

destroy :: [Dyn] -> SM Dyn
destroy ds = case flatten ds of
  [Dyn t value] -> Dyn TBool <$> destroyValue t value
  xs -> bad "selfdestruct" xs

create :: Bool -> [Dyn] -> SM Dyn
create salted ds = case (salted, flatten ds) of
  (False, Dyn TStr name : Dyn TStr source : args) -> deploy Nothing name source args
  (True, salt : Dyn TStr name : Dyn TStr source : args) -> deploy (Just salt) name source args
  (_, xs) -> bad "create expects contract name and source" xs
  where
    deploy salt name source args
      | T.null name || T.null source = bad "empty contract name or source" ds
      | otherwise = do
          Dyn TAddr <$> Runtime.createCode salt name source args

derive :: Address -> [Dyn] -> SM Address
derive creator ds = case flatten ds of
  Dyn TStr salt : Dyn TStr name : args -> do
    Runtime.derive creator salt name args
  xs -> bad "derive expects salt and contract name" xs

recover :: [Dyn] -> SM Dyn
recover ds = case flatten ds of
  [Dyn ht h, Dyn TInt v, Dyn rt' r, Dyn st s] -> Dyn TAddr <$> recoverValue ht rt' st h v r s
  xs -> bad "ecrecover" xs

legacyKeccak :: [Dyn] -> SM T.Text
legacyKeccak ds = Runtime.hashInput (flatten ds) >>= either
  (\bs -> Metered.keccak256 bs >>= fromDyn TStr . Dyn TBytes)
  (fmap T.pack . Metered.hashHex Hashing.keccak256)

keccakRLP :: [Dyn] -> SM B.ByteString
keccakRLP ds = Runtime.hashInput (flatten ds) >>= Metered.keccak256RLP . either rlpEncode id

ecPoint :: (Natural, Natural) -> HL '[Natural, Natural]
ecPoint (x, y) = x :* y :* HNil

ecPairing :: Seq (Cell Natural) -> SM Bool
ecPairing xs = Crypto.ecPairing . map toInteger =<< traverse (readCell TUInt) (toList xs)

addmodValue, mulmodValue :: Integer -> Integer -> Integer -> SM Integer
addmodValue = Metered.addmod
mulmodValue = Metered.mulmod

integerValue :: Ty a -> a -> SM Integer
integerValue t = case t of
  TUInt -> MeteredCasts.int . toInteger
  TInt -> MeteredCasts.int
  TEnum _ _ -> MeteredCasts.int . enumNumber
  TDecimal -> MeteredCasts.int
  TStr -> MeteredCasts.int
  TBytes -> MeteredCasts.int
  TAddr -> MeteredCasts.int
  TUnit -> MeteredCasts.int
  TRef _ -> const $ MeteredCasts.int ()
  _ -> invalidCast "integer cast" t

decimalValue :: Ty a -> a -> SM Decimal
decimalValue t = case t of
  TUInt -> MeteredCasts.decimal . toInteger
  TInt -> MeteredCasts.decimal
  TDecimal -> MeteredCasts.decimal
  TStr -> MeteredCasts.decimal
  TUnit -> MeteredCasts.decimal
  TRef _ -> const $ MeteredCasts.decimal ()
  _ -> invalidCast "decimal cast" t

addressValue :: Ty a -> a -> SM Address
addressValue t = case t of
  TAddr -> MeteredCasts.address
  TContract _ -> MeteredCasts.address
  TUInt -> MeteredCasts.address . toInteger
  TInt -> MeteredCasts.address
  TBytes -> MeteredCasts.address
  TStr -> MeteredCasts.address
  TUnit -> MeteredCasts.address
  TRef _ -> const $ MeteredCasts.address ()
  _ -> invalidCast "address cast" t

stringValue :: Ty a -> a -> SM T.Text
stringValue t = case t of
  TStr -> MeteredCasts.string
  TAddr -> MeteredCasts.string
  TUInt -> MeteredCasts.string . toInteger
  TInt -> MeteredCasts.string
  TBool -> MeteredCasts.string
  TBytes -> MeteredCasts.string
  TUnit -> MeteredCasts.string
  TRef _ -> const $ MeteredCasts.string ()
  _ -> invalidCast "string cast" t

stringBase :: Integer -> Integer -> SM T.Text
stringBase value base = MeteredCasts.string (value, base)

stringWidth :: Integer -> Integer -> Integer -> SM T.Text
stringWidth value base width = MeteredCasts.string (value, base, width)

stringEncoding :: B.ByteString -> T.Text -> SM T.Text
stringEncoding value encoding = MeteredCasts.string (value, encoding)

recoverValue :: Ty h -> Ty r -> Ty s -> h -> Integer -> r -> s -> SM Address
recoverValue ht rt' st = recoverTyped (recoverFunction ht) (integerValue rt') (integerValue st)

recoverFunction :: Ty h -> h -> SM (Integer -> Integer -> Integer -> SM Address)
recoverFunction t = case t of
  TBytes -> pure . Metered.ecrecover
  TUInt -> pure . Metered.ecrecover . toInteger
  TInt -> pure . Metered.ecrecover
  TAddr -> pure . Metered.ecrecover
  TStr -> pure . Metered.ecrecover
  TUnit -> pure . Metered.ecrecover
  _ -> invalidCast "ecrecover hash" t

recoverTyped :: (h -> SM (Integer -> Integer -> Integer -> SM Address)) -> (r -> SM Integer) -> (s -> SM Integer) -> h -> Integer -> r -> s -> SM Address
recoverTyped prepare rArg sArg h v r s = do
  function <- prepare h
  rValue <- rArg r
  sValue <- sArg s
  function v rValue sValue

destroyValue :: Ty a -> a -> SM Bool
destroyValue t value = addressValue t value >>= destroyAddress

destroyAddress :: Address -> SM Bool
destroyAddress = Blockchain.selfdestruct

createValue :: T.Text -> T.Text -> [Dyn] -> SM Address
createValue name source args = deployValue Nothing name source (flatten args)

createSaltedValue :: Ty a -> a -> T.Text -> T.Text -> [Dyn] -> SM Address
createSaltedValue t salt name source args = deployValue (Just $ Dyn t salt) name source (flatten args)

deployValue :: Maybe Dyn -> T.Text -> T.Text -> [Dyn] -> SM Address
deployValue salt name source args
  | T.null name || T.null source = bad "empty contract name or source" $
      maybe id (:) salt [Dyn TStr name, Dyn TStr source] ++ args
  | otherwise = do
      Runtime.createCode salt name source args

-- These factories select and compose typed encoders once, while compiling.
abiEncoder :: Bool -> Ty a -> a -> SM (Bool, B.ByteString)
abiEncoder packed t = case t of
  TUInt -> scalar (ABI.encodeInt256 . toInteger)
  TInt -> scalar ABI.encodeInt256
  TBool -> scalar $ \b -> if packed then B.singleton (if b then 1 else 0) else ABI.encodeUint256 (if b then 1 else 0)
  TAddr -> \value -> do
    encoded <- Casts.bytes value
    pure (False, (if packed then id else ABI.padLeft32) encoded)
  TEnum _ _ -> scalar $ ABI.encodeUint256 . enumNumber
  TWireEnum _ _ -> scalar ABI.encodeUint256
  TBytes -> dynamic id
  TStr -> dynamic $ BC.pack . T.unpack
  TArr element ->
    let encodeElement = abiEncoder packed element
    in encodeElement `seq` \values -> do
      fields <- traverse (\cell -> readCell element cell >>= encodeElement) $ toList values
      let encoded = if packed then ABI.abiEncodePacked (map snd fields) else ABI.abiEncode fields
      pure (not packed, if packed then encoded else ABI.encodeDynamicArray (length fields) encoded)
  TRaw -> unknown t
  TWireArray -> unknown t
  TAlias _ _ -> const $ diverge "native alias escaped"
  TMaybe _ -> const $ diverge "native internal value escaped"
  _ -> const $ pure (False, if packed then B.empty else ABI.encodeUint256 0)
  where
    scalar :: (b -> B.ByteString) -> b -> SM (Bool, B.ByteString)
    scalar encodeScalar = \value -> pure (False, encodeScalar value)
    dynamic :: (b -> B.ByteString) -> b -> SM (Bool, B.ByteString)
    dynamic bytes = \value -> pure (not packed, (if packed then id else ABI.encodeDynamicBytes) (bytes value))
    unknown :: Ty b -> b -> SM (Bool, B.ByteString)
    unknown ty = \value -> do
      let d = Dyn ty value
      encoded <- Runtime.encodeArguments packed [d]
      let isDynamic = not packed && dynamicValue d
      pure (isDynamic, if isDynamic then B.drop 32 encoded else encoded)
    dynamicValue :: Dyn -> Bool
    dynamicValue (Dyn ty value) = case ty of
      TBytes -> True
      TStr -> True
      TArr _ -> True
      TWireArray -> True
      TRaw -> case value of [d] -> dynamicValue d; _ -> False
      _ -> False

abiArguments :: Bool -> Fields args -> HL args -> SM B.ByteString
abiArguments packed fields = withArgumentTuple fields $ \tuple ->
  let encoder = arguments (abiEncoder packed) fields
   in encoder `seq` \values -> MeteredABI.encodeArguments packed (tuple values) (encoder values)

arguments :: (forall a. Ty a -> a -> SM result) -> Fields args -> HL args -> SM [result]
arguments _ FNil = const $ pure []
arguments convert (FCons _ t fields) =
  let first = convert t
      remaining = arguments convert fields
  in first `seq` remaining `seq` \(HCons cell values) -> (:) <$> (readCell t cell >>= first) <*> remaining values
