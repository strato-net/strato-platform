{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeSynonymInstances #-}

module Blockchain.SolidVM.SetGet
  ( setVar,
    assignmentValue,
    memoryValue,
    getStorageValue,
    getVar,
    getMemberBase,
    getIntForBoundsCheck,
    getIntEither,
    getIntValEither,
    getInt,
    getIntVal,
    int,
    getRealNum,
    getBool,
    getBoolVal,
    getAddress,
    getAddressVal,
    getString,
    getStringVal,
    getBytes,
    getBytesVal,
    deleteVar,
    isReferenceType,
    Layout (..),
    layout,
    enumMembers,
    declaredType,
    fromStorage,
    toMemory,
    inMemory,
    placeIn,
    toBasic,
    fromBasic,
    showSM,
    forceValue,
    enforceUnsignedType,
    typedVariable,
    typedElement,
    typedStructField
  )
where

import Control.Exception (throw)
import Text.Format (format)
import qualified Blockchain.Data.BlockHeader as BlockHeader
import Blockchain.Data.Util
import Blockchain.DB.SolidStorageDB
import qualified Blockchain.SolidVM.Builtins.Operations.Metered as Metered
import Blockchain.SolidVM.GasInfo (MonadBuiltinGas (..))
import Blockchain.SolidVM.Builtins.Size.Values (basicSize, chargeNested)
import qualified Blockchain.SolidVM.Environment as Env
import Blockchain.SolidVM.Exception
import Blockchain.SolidVM.SM
import Blockchain.EthConf (ethConf, networkConfig)
import qualified Blockchain.EthConf.Model as Conf
import Blockchain.Strato.Model.Address
import Control.Monad
import Control.Applicative ((<|>))
import Control.Lens ((^.))
import Control.Monad.IO.Class
import Data.Bool (bool)
import Data.List (unsnoc)
import Data.Maybe (fromMaybe, isJust, isNothing)
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Base16 as B16
import qualified Data.ByteString.UTF8 as UTF8
import Data.Decimal
import qualified Data.Map as M
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import qualified Data.Vector as V
import SolidVM.Model.SolidString
import qualified SolidVM.Model.Type as SVMType
import qualified SolidVM.Model.CodeCollection as CC
import qualified SolidVM.Model.Storable as MS
import SolidVM.Model.Value
import Text.Read (readMaybe)
import UnliftIO

fromBasic :: MS.BasicValue -> Value
fromBasic = \case
  MS.BInteger i -> SInteger i
  MS.BString s -> case decodeUtf8' s of
    Right t -> SString $ T.unpack t
    Left _ -> SString $ BC.unpack s
  MS.BBytes bs -> SBytes bs
  MS.BDecimal v -> SDecimal $ read $ BC.unpack v
  MS.BBool b -> SBool b
  MS.BAddress a -> SAddress a False
  MS.BContract n a -> SContract n a
  MS.BEnumVal k v num -> SEnumVal k v num
  MS.BDefault -> SNULL

toBasic :: Integer -> Value -> Maybe MS.BasicValue
toBasic currentBlockNum = \case
  SIntegral i -> Just $ MS.BInteger i
  SString s -> Just . MS.BString . encodeUtf8 $ T.pack s
  SDecimal v -> Just $ MS.BDecimal $ BC.pack $ show v
  SBool b -> Just $ MS.BBool b
  SAddress a _ -> Just $ MS.BAddress a
  SContract n a -> Just $ MS.BContract n a
  SEnumVal k t num -> Just $ MS.BEnumVal k t num
  SUserDefined _ _ x -> toBasic currentBlockNum x
  SBytes bs -> Just $ MS.BBytes bs
  SNULL ->
    let heliumToBasicForkBlock = 33918 :: Integer
        snullToBasicEnabled = not (Conf.networkID (networkConfig ethConf) == 114784819836269 && currentBlockNum < heliumToBasicForkBlock)
     in if snullToBasicEnabled then Just MS.BDefault else Nothing
  _ -> Nothing

setVar :: MonadSM m => Variable -> Value -> m ()
setVar (Constant dst) src = setVal dst src
setVar (Variable t var) val = setMemory t var val
setVar (TypedVariable t (Variable _ var)) val = enforceUnsignedType t val >>= setMemory t var
setVar typed@(TypedVariable t (Constant (SReference path))) val = storageCopyForkActive >>= \case
  True -> writePlace (Just t) path val
  False -> enforceUnsignedType t val >>= setVar (untyped typed)
  where
    untyped (TypedVariable _ inner) = inner
    untyped other = other
setVar (TypedVariable t var) val = enforceUnsignedType t val >>= setVar var

-- | Give a variable in memory a value. A variable that names a place in
-- storage is given another place to name; any other holds what 'toMemory'
-- makes of the value.
setMemory :: MonadSM m => SVMType.Type -> IORef Value -> Value -> m ()
setMemory t var val = do
  Metered.localWrite
  held <- liftIO $ readIORef var
  forked <- storageCopyForkActive
  names <- if forked && t /= undeterminedType
    then (\contract (_, cc) -> isReferenceType cc contract t) <$> getCurrentContract <*> getCurrentCodeCollection
    else pure False
  liftIO . writeIORef var =<< case (held, val) of
    (SReference _, SReference _) -> pure val
    -- A storage variable declared without a value is given its place.
    (SUnboundStorage, SReference _) -> pure val
    (SUnboundStorage, _) -> throw (TypeError "a storage reference can only be given another place in storage" $ T.unpack (renderValueShallow val))
    (SNULL, SReference _) | names -> pure val
    (SReference _, _) | names -> throw (TypeError "a storage reference can only be given another place in storage" $ T.unpack (renderValueShallow val))
    (_, SReference _) | forked, t /= undeterminedType -> toMemory t val
    _ -> memoryValue val

-- | A value as memory holds it. An array or struct built from plain values is
-- given a cell for each part before it is stored, so that every name it is
-- then assigned to refers to the same parts. Nothing is done before
-- 'memoryReferenceForkActive'.
memoryValue :: MonadSM m => Value -> m Value
memoryValue value = case value of
  SArray t cells | Just first <- cells V.!? 0, plain first -> shared $ SArray t <$> traverse cell cells
  SStruct name fields | any plain fields -> storageCopyForkActive >>= bool (pure value) (SStruct name <$> traverse cell fields)
  _ -> pure value
  where
    shared build = memoryReferenceForkActive >>= bool (pure value) build
    cell part = if plain part then createVar =<< memoryValue =<< plainValue part else pure part
    plain (Constant _) = True
    plain (TypedVariable _ var) = plain var
    plain (Variable _ _) = False
    plainValue (TypedVariable _ var) = plainValue var
    plainValue (Constant v) = pure v
    plainValue (Variable _ ref) = liftIO (readIORef ref)

assignmentValue :: MonadSM m => Variable -> Value -> m Variable
assignmentValue destination original = case original of
  SIntegral _ -> Constant <$> case destination of
    TypedVariable typ _ -> enforceUnsignedType typ original
    Constant (SReference key) -> storageValueType key >>= maybe (pure original) (`enforceUnsignedType` original)
    _ -> pure original
  _ -> pure (Constant original)

enforceUnsignedType :: MonadSM m => SVMType.Type -> Value -> m Value
enforceUnsignedType t value = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  coerceUnsignedValue contract cc t value

typedVariable :: MonadSM m => SVMType.Type -> Variable -> m Variable
typedVariable t var = pure $ case var of
  TypedVariable existing _ | existing == t -> var
  _ -> TypedVariable t var

typedElement :: MonadSM m => Variable -> Variable -> m Variable
typedElement (TypedVariable (SVMType.Array element _) _) = typedVariable element
typedElement (TypedVariable (SVMType.Mapping _ _ element _ _) _) = typedVariable element
typedElement _ = pure

typedStructField :: MonadSM m => Variable -> SolidString -> SolidString -> Variable -> m Variable
typedStructField parent name field var = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  let declared = case parent of
        TypedVariable (SVMType.UnknownLabel n) _ -> n
        TypedVariable (SVMType.Struct _ n) _ -> n
        _ -> name
      (owner, structName) = case T.splitOn "." declared of
        prefix : rest | not (null rest), Just ct <- M.lookup prefix (cc ^. CC.contracts) -> (ct, T.intercalate "." rest)
        _ -> (contract, declared)
      defs = M.lookup structName (owner ^. CC.structs) <|> M.lookup structName (cc ^. CC.flStructs)
      qualify t = case t of
        SVMType.UnknownLabel n | owner ^. CC.contractName /= contract ^. CC.contractName, M.member n (owner ^. CC.structs) -> SVMType.UnknownLabel (owner ^. CC.contractName <> "." <> n)
        SVMType.Array element size -> SVMType.Array (qualify element) size
        _ -> t
      typ = defs >>= lookup field . map (\(n, f, _) -> (n, qualify $ CC.fieldTypeType f))
  maybe (pure var) (`typedVariable` var) typ

storageValueType :: MonadSM m => MS.StoragePath -> m (Maybe SVMType.Type)
storageValueType path = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  pure $ declaredType cc contract path

-- | The type a contract declares for a place in its storage.
declaredType :: CC.CodeCollection -> CC.Contract -> MS.StoragePath -> Maybe SVMType.Type
declaredType cc contract (MS.StoragePath pieces) =
  let descend _ t [] = Just t
      descend owner (SVMType.UserDefined _ actual) rest = descend owner actual rest
      descend owner (SVMType.Mapping _ key element _ _) (MS.Index index : rest) = do
        case (key, readMaybe $ BC.unpack index :: Maybe Integer) of
          (SVMType.Int (Just False) _, Just n) | n < 0 -> throw (ArithmeticException "unsigned mapping key underflow" (show n))
          _ -> pure ()
        descend owner element rest
      descend owner (SVMType.Array element _) (MS.Index _ : rest) = descend owner element rest
      descend _ (SVMType.Array _ _) [MS.Field "length"] = Just (SVMType.Int (Just False) Nothing)
      descend owner (SVMType.Struct _ name) rest = descend owner (SVMType.UnknownLabel name) rest
      descend _ (SVMType.UnknownLabel name) rest | prefix : names <- T.splitOn "." name, not (null names), Just ct <- M.lookup prefix (cc ^. CC.contracts) =
        descend ct (SVMType.UnknownLabel $ T.intercalate "." names) rest
      descend owner (SVMType.UnknownLabel name) (MS.Field field : rest) = do
        defs <- M.lookup name (owner ^. CC.structs) <|> M.lookup name (cc ^. CC.flStructs)
        typ <- lookup (stringToLabel $ BC.unpack field) [(n, CC.fieldTypeType f) | (n, f, _) <- defs]
        descend owner typ rest
      descend _ _ _ = Nothing
   in case pieces of
        MS.Field name : rest -> do
          def <- M.lookup (stringToLabel $ BC.unpack name) (contract ^. CC.storageDefs)
          descend contract (def ^. CC.varType) rest
        _ -> Nothing

-- | How a value of a type is laid out in storage.
data Layout
  = -- | One slot holds the whole value: a number, bool, address, string, bytes, enum or contract.
    Single
  | -- | An array: a place for each element, and a length unless the type fixes it.
    Elements SVMType.Type (Maybe Int)
  | -- | A struct: a place for each field. The names in the field types are resolved in the contract.
    Fields CC.Contract [(SolidString, SVMType.Type)]
  | -- | A mapping: a place for each key. The keys in use are not recorded, so it cannot be read, copied or cleared as a whole.
    Entries

layout :: CC.CodeCollection -> CC.Contract -> SVMType.Type -> Layout
layout cc contract = \case
  SVMType.UserDefined _ actual -> layout cc contract actual
  SVMType.Array element size -> Elements element (fromIntegral <$> size)
  SVMType.Mapping {} -> Entries
  SVMType.Struct _ name -> layout cc contract (SVMType.UnknownLabel name)
  SVMType.UnknownLabel name
    | prefix : names <- T.splitOn "." name, not (null names), Just owner <- M.lookup prefix (cc ^. CC.contracts) ->
        layout cc owner (SVMType.UnknownLabel $ T.intercalate "." names)
    | Just defs <- M.lookup name (contract ^. CC.structs) <|> M.lookup name (cc ^. CC.flStructs) ->
        Fields contract [(field, CC.fieldTypeType fieldType) | (field, fieldType, _) <- defs]
  _ -> Single

-- | The members of an enum, when the type names one.
enumMembers :: CC.CodeCollection -> CC.Contract -> SVMType.Type -> Maybe [SolidString]
enumMembers cc contract = \case
  SVMType.UnknownLabel name
    | prefix : names <- T.splitOn "." name, not (null names), Just owner <- M.lookup prefix (cc ^. CC.contracts) ->
        enumMembers cc owner (SVMType.UnknownLabel $ T.intercalate "." names)
    | otherwise -> fst <$> (M.lookup name (contract ^. CC.enums) <|> M.lookup name (cc ^. CC.flEnums))
  _ -> Nothing

-- | Whether a value of the type lives in storage as a place holding its
-- parts, and in memory as an object that names can share: an array, a struct
-- or a mapping.
isReferenceType :: CC.CodeCollection -> CC.Contract -> SVMType.Type -> Bool
isReferenceType cc contract t = case layout cc contract t of
  Single -> False
  _ -> True

elementPath :: MS.StoragePath -> Int -> MS.StoragePath
elementPath path i = path `MS.snoc` MS.Index (BC.pack $ show i)

fieldPath :: MS.StoragePath -> SolidString -> MS.StoragePath
fieldPath path field = path `MS.snoc` MS.Field (BC.pack $ labelToString field)

lengthPath :: MS.StoragePath -> MS.StoragePath
lengthPath path = path `MS.snoc` MS.Field "length"

-- | The value one slot holds: what was stored there, or the initial value of
-- the type when nothing was.
readSlot :: MonadSM m => Address -> CC.CodeCollection -> CC.Contract -> SVMType.Type -> MS.StoragePath -> m Value
readSlot address cc contract t path = do
  stored <- Metered.storageRead path basicSize (getSolidStorageKeyVal' address path)
  value <- case stored of
    MS.BDefault -> createDefaultValue cc contract t
    _ -> pure $ fromBasic stored
  coerceUnsignedValue contract cc t value

-- | Put a value in one slot of the running contract.
writeSlot :: MonadSM m => MS.StoragePath -> MS.BasicValue -> m ()
writeSlot path basic = do
  frame <- getCurrentCallInfo
  when (readOnly frame) $ throw (InvalidWrite "Invalid write during read-only access" $ format path)
  Metered.storageWrite path (basicSize basic)
  markDiffForAction (currentAddress frame) path basic
  putSolidStorageKeyVal' (currentAddress frame) path basic

arrayLength :: MonadSM m => Address -> MS.StoragePath -> Maybe Int -> m Int
arrayLength _ _ (Just fixed) = pure fixed
arrayLength address path Nothing = do
  stored <- Metered.storageRead (lengthPath path) basicSize (getSolidStorageKeyVal' address (lengthPath path))
  fromIntegral <$> getIntVal (fromBasic stored)

-- | Visiting an element is paid for before it is done: the length of an array
-- in storage is whatever its contract set it to.
visit :: MonadSM m => m ()
visit = chargeBuiltinGas 1

-- | Copy what a place in storage holds into memory. The copy is a new array or
-- struct: it does not change when the place does. A mapping cannot be copied,
-- nor can an array of mappings; a mapping inside a struct is left out.
fromStorage :: MonadSM m => Address -> CC.CodeCollection -> CC.Contract -> SVMType.Type -> MS.StoragePath -> m Value
fromStorage address cc contract t path = case layout cc contract t of
  Single -> readSlot address cc contract t path
  Entries -> throw (TypeError "a mapping cannot be copied out of storage" $ format path)
  Elements element fixed -> do
    count <- arrayLength address path fixed
    SArray element . V.fromList <$> forM [0 .. count - 1] (\i -> visit >> (createVar =<< fromStorage address cc contract element (elementPath path i)))
  Fields owner fields -> do
    loaded <- forM [(field, fieldType) | (field, fieldType) <- fields, copied owner fieldType] $ \(field, fieldType) ->
      (field,) <$> (createVar =<< fromStorage address cc owner fieldType (fieldPath path field))
    pure $ SStruct (structName t) (M.fromList loaded)
  where
    copied owner fieldType = case layout cc owner fieldType of
      Entries -> False
      _ -> True
    structName = \case
      SVMType.UserDefined _ actual -> structName actual
      SVMType.Struct _ name -> name
      SVMType.UnknownLabel name -> name
      _ -> ""

-- | Replace what a place in storage holds with a copy of a value: an array or
-- struct from memory, another place in storage, or a plain value. Whatever the
-- place held and the value does not is cleared.
toStorage :: MonadSM m => CC.CodeCollection -> CC.Contract -> SVMType.Type -> MS.StoragePath -> Value -> m ()
toStorage cc contract t path value = case (layout cc contract t, value) of
  (Entries, _) -> throw (TypeError "a mapping cannot be assigned" $ format path)
  (_, SReference source)
    | source == path -> pure ()
    | otherwise -> do
        address <- currentAddress <$> getCurrentCallInfo
        toStorage cc contract t path =<< fromStorage address cc contract t source
  (Single, _) -> do
    checked <- coerceUnsignedValue contract cc t value
    blockNumber <- BlockHeader.number . Env.blockHeader <$> getEnv
    case checked of
      SString text -> writeSlot path . MS.BString $ UTF8.fromString text
      _ -> maybe (throw (TypeError "this value cannot be stored in one slot" $ T.unpack (renderValueShallow value))) (writeSlot path) (toBasic blockNumber checked)
  (_, SNULL) -> clearStorage cc contract t path
  (Elements element fixed, SArray _ cells) -> do
    address <- currentAddress <$> getCurrentCallInfo
    before <- arrayLength address path fixed
    when (isNothing fixed) $ writeSlot (lengthPath path) . MS.BInteger . fromIntegral $ V.length cells
    V.imapM_ (\i cell -> visit >> (toStorage cc contract element (elementPath path i) =<< getVar cell)) cells
    forM_ [V.length cells .. before - 1] $ \i -> visit >> clearStorage cc contract element (elementPath path i)
  (Fields owner fields, SStruct _ given) -> forM_ fields $ \(field, fieldType) -> case layout cc owner fieldType of
    Entries -> pure ()
    _ -> toStorage cc owner fieldType (fieldPath path field) =<< maybe (createDefaultValueWith visit cc owner fieldType) getVar (M.lookup field given)
  _ -> throw (TypeError "this value cannot be stored as the declared type" $ format (path, renderValueShallow value))

-- | Return a place in storage to the initial value of its type, with
-- everything inside it. A mapping is left as it is.
clearStorage :: MonadSM m => CC.CodeCollection -> CC.Contract -> SVMType.Type -> MS.StoragePath -> m ()
clearStorage cc contract t path = case layout cc contract t of
  Single -> writeSlot path MS.BDefault
  Entries -> pure ()
  Elements element fixed -> do
    address <- currentAddress <$> getCurrentCallInfo
    count <- arrayLength address path fixed
    forM_ [0 .. count - 1] $ \i -> visit >> clearStorage cc contract element (elementPath path i)
    when (isNothing fixed) $ writeSlot (lengthPath path) MS.BDefault
  Fields owner fields -> forM_ fields $ \(field, fieldType) -> clearStorage cc owner fieldType (fieldPath path field)

-- | What a memory variable of a type holds after it is given a value. A place
-- in storage holding an array or struct is copied; an array or struct that is
-- already in memory is shared, and its parts are given cells so that every
-- name it has sees a write to it.
toMemory :: MonadSM m => SVMType.Type -> Value -> m Value
toMemory t = \case
  value@(SReference path) -> do
    address <- currentAddress <$> getCurrentCallInfo
    contract <- getCurrentContract
    (_, cc) <- getCurrentCodeCollection
    case layout cc contract t of
      -- A mapping exists only in storage: a variable of that type names it.
      Entries -> pure value
      _ -> fromStorage address cc contract t path
  value -> memoryValue value

-- | A value as it is outside storage: a place holding an array or struct
-- becomes a copy of what it holds. Used wherever a value is put into a memory
-- array or struct, encoded, hashed or emitted. The place is read by the type
-- the running contract declares for it, or failing that the type of what it
-- is being put into, when that is known.
inMemory :: MonadSM m => Maybe SVMType.Type -> Value -> m Value
inMemory into value = case value of
  SUnboundStorage -> throw (Require (Just "unbound storage reference"))
  SReference path -> storageCopyForkActive >>= \case
    False -> pure value
    True -> (<|> mfilter (/= undeterminedType) into) <$> storageValueType path >>= maybe (pure value) (`toMemory` value)
  _ -> pure value

-- | The place reached from another by a field, an index or its length. When
-- the running contract declares no type for it, as in a library function
-- handed a place of its caller's, it carries the type it was reached through.
placeIn :: MonadSM m => Variable -> MS.StoragePath -> Maybe SolidString -> m Variable
placeIn parent path member = do
  let place = Constant (SReference path)
  forked <- storageCopyForkActive
  declared <- storageValueType path
  if not forked || isJust declared
    then pure place
    else case (parent, member) of
      (TypedVariable (SVMType.Array _ Nothing) _, Just "length") -> typedVariable (SVMType.Int (Just False) Nothing) place
      (TypedVariable _ _, Just field) -> typedStructField parent "" field place
      (TypedVariable _ _, Nothing) -> typedElement parent place
      _ -> pure place

setVal :: MonadSM m => Value -> Value -> m ()
-- If val is a simple value, assign it. If it
-- is deeper, read the subfields and assign to their adjustment

setVal (SUserDefined a _ _) (SUserDefined _ _ _) =
  throw (UnsupportedFeature "user defined type assignment" (labelToString a))
setVal (STuple dstVector) (STuple srcVector) =
  if V.length dstVector /= V.length srcVector
    then throw (TypeError "you are trying to set the value of a tuple to another tuple of the wrong length:\n" (format (V.toList dstVector) ++ "\n" ++ format (V.toList srcVector)))
    else do
      let zipped = V.zip dstVector srcVector
      --We get the values first so in the case of (x,y) = (y,x) we can still set the variables to the correct values
      zipped' <- forM zipped $ \(dstItem, srcItemVar) -> do
        -- An array or struct in memory is handed on as it is, so that both names share it.
        srcItemVal <- weakGetVar srcItemVar >>= \case
          SReference {} -> getVar srcItemVar
          held -> pure held
        return (dstItem, srcItemVal)
      forM_ zipped' $ \(dstItem, srcItemVal) -> do
        setVar dstItem srcItemVal
setVal (SReference path) src = storageCopyForkActive >>= \case
  False -> writeBeforeCopyRules path src
  True -> writePlace Nothing path src
setVal (SIntegral dst) (SIntegral _) = throw (ImmutableError "Cannot assign immutable or constants after assigned ->" (show dst)) -- typeError "Cannot assign immutables after assigned" ("src = " ++ show src ++ ", dst = " ++ show dst)
setVal (SNULL) _ = return ()
setVal dst src = throw (TypeError "unknown case called in setVal (Probably tried to change the value of a constant):" ("src = " ++ T.unpack (renderValueShallow src) ++ ", dst = " ++ T.unpack (renderValueShallow dst)))

-- | Write a value into a place by the place's declared type: the one the
-- running contract declares, or failing that the one it was reached through.
-- Making an array shorter clears what is cut off.
writePlace :: MonadSM m => Maybe SVMType.Type -> MS.StoragePath -> Value -> m ()
writePlace reached path@(MS.StoragePath pieces) src = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  declared <- (<|> reached) <$> storageValueType path
  case unsnoc pieces of
    Just (parent, MS.Field "length") | Just (SVMType.Array element Nothing) <- declaredType cc contract (MS.StoragePath parent), SIntegral wanted <- src -> do
      address <- currentAddress <$> getCurrentCallInfo
      before <- arrayLength address (MS.StoragePath parent) Nothing
      forM_ [fromIntegral wanted .. before - 1] $ \i -> visit >> clearStorage cc contract element (elementPath (MS.StoragePath parent) i)
    _ -> pure ()
  toStorage cc contract (fromMaybe (typeOfValue src) declared) path src

-- | How a place in storage was written before 'storageCopyForkActive': by the
-- shape of the value it was handed, whatever the declared type. Kept only so
-- that blocks before the fork replay as they ran.
writeBeforeCopyRules :: MonadSM m => MS.StoragePath -> Value -> m ()
writeBeforeCopyRules dst = \case
  SReference src -> do
    len <- getInt (Constant $ SReference $ src `MS.snoc` MS.Field "length")
    setVal (SReference $ dst `MS.snoc` MS.Field "length") $ SInteger len
    forM_ [0 .. len - 1] $ \i -> do
      let i' = BC.pack $ show i
      setVal (SReference $ dst `MS.snoc` MS.Index i')
        =<< getVar (Constant $ SReference $ src `MS.snoc` MS.Index i')
  SStruct _ fs ->
    forM_ (M.toList fs) $ \(f, var) ->
      setVal (SReference $ dst `MS.snoc` MS.Field (BC.pack $ labelToString f)) =<< weakGetVar var
  SArray _ fs -> do
    let len = length fs
    setVal (SReference $ dst `MS.snoc` MS.Field "length") $ SInteger $ fromIntegral len
    forM_ [0 .. len - 1] $ \i -> do
      let i' = BC.pack $ show i
      elementVal <- getVar $ fs V.! i
      setVal (SReference $ dst `MS.snoc` MS.Index i') elementVal
  src -> do
    checked <- storageValueType dst >>= maybe (pure src) (`enforceUnsignedType` src)
    cci <- getCurrentCallInfo
    let ro = readOnly cci
        addr = currentAddress cci
    when ro $ throw (InvalidWrite "Invalid write during read-only access" $ "src: " ++ T.unpack (renderValueShallow src) ++ ", dst: " ++ T.unpack (renderValueShallow (SReference dst)))
    basicSrc <- case checked of
      SString text -> pure . Just . MS.BString . UTF8.fromString $ text
      _ -> do
        currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
        pure $ toBasic currentBlockNum checked
    case basicSrc of
      Nothing -> throw (TypeError "non basic solidity type cannot be stored atomically" $ T.unpack (renderValueShallow src))
      Just b -> do
        Metered.storageWrite dst (basicSize b)
        markDiffForAction addr dst b
        putSolidStorageKeyVal' addr dst b

getStorageValue :: (HasSolidStorageDB m, MonadBuiltinGas m) => Address -> MS.StoragePath -> m Value
getStorageValue addr key = do
  theValue <- Metered.storageRead key basicSize (getSolidStorageKeyVal' addr key)
  case theValue of
    MS.BDefault -> pure $ SReference key
    _ -> pure $ fromBasic theValue

-- Inspect aggregate layout without charging a read of a nonexistent slot.
getMemberBase :: MonadSM m => Variable -> m Value
getMemberBase (Constant (SReference key)) = do
  address <- getCurrentAddress
  basic <- getSolidStorageKeyVal' address key
  case basic of
    MS.BDefault -> pure (SReference key)
    _ -> fromBasic <$> Metered.storageRead key basicSize (pure basic)
getMemberBase variable = getVar variable

-- The operand itself is charged when consumed; validating it is not another read.
getIntForBoundsCheck :: MonadSM m => Variable -> m Integer
getIntForBoundsCheck (Constant (SReference key)) = do
  address <- getCurrentAddress
  basic <- getSolidStorageKeyVal' address key
  getIntVal (fromBasic basic)
getIntForBoundsCheck variable = getInt variable

--fromm variable to value
getVar :: MonadSM m => Variable -> m Value
getVar (TypedVariable t (Constant (SReference key))) = storageCopyForkActive >>= \case
  True -> readPlace (Just t) key
  False -> do
    value <- getVar (Constant (SReference key))
    case value of
      SArray _ _ -> pure value
      SMap _ _ _ -> pure value
      SStruct _ _ -> pure value
      _ -> enforceUnsignedType t value
getVar (Constant (SReference key)) = do
  address <- currentAddress <$> getCurrentCallInfo
  storageCopyForkActive >>= \case
    True -> readPlace Nothing key
    -- Before the fork a slot holding nothing read as a reference to itself, whatever its type.
    False -> do
      value <- getStorageValue address key
      typ <- storageValueType key
      maybe (pure value) (`enforceUnsignedType` value) typ
getVar (Constant (SStruct s ma)) = do
  resolved <-
    mapM
      ( \var -> do
          v <- getVar var
          return $ Constant v
      )
      ma
  return $ SStruct s resolved
getVar (Constant (SArray t vc)) = do
  resolved <-
    V.mapM
      ( \var -> do
          v <- getVar var
          return $ Constant v
      )
      vc
  return $ SArray t resolved
getVar (Constant (STuple vct)) = do
  resolved <-
    V.mapM
      ( \var -> do
          -- An array or struct in memory is handed on as it is, so that whoever receives it shares it.
          v <- weakGetVar var >>= \case
            SReference {} -> getVar var
            held -> pure held
          return $ Constant v
      )
      vct
  return $ STuple resolved
getVar (Constant (SMap keyT valueT mp)) = do
  resolved <-
    mapM
      ( \var -> do
          v <- getVar var
          return $ Constant v
      )
      mp
  return $ SMap keyT valueT resolved
getVar (Constant (SPush v (Just var))) = do
  resolved <- getVar var
  return $ SPush v (Just $ Constant resolved)
getVar (Constant v) = return v
getVar var@Variable{} = weakGetVar var
getVar (TypedVariable t v) = do
  value <- getVar v
  case value of
    SArray _ _ -> pure value
    SMap _ _ _ -> pure value
    SStruct _ _ -> pure value
    _ -> enforceUnsignedType t value

-- | Read a place by its declared type: the one the running contract declares,
-- or failing that the one it was reached through. A value type gives its
-- value; an array, struct or mapping gives the place.
readPlace :: MonadSM m => Maybe SVMType.Type -> MS.StoragePath -> m Value
readPlace reached key = do
  address <- currentAddress <$> getCurrentCallInfo
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  (<|> reached) <$> storageValueType key >>= \case
    Just t -> case layout cc contract t of
      Single -> readSlot address cc contract t key
      _ -> pure $ SReference key
    Nothing -> getStorageValue address key

-- | Fully evaluate a value: every nested cell and storage reference is
-- resolved, so the result holds only 'Constant's and can leave the VM.
forceValue :: MonadSM m => Value -> m Value
forceValue value = chargeNested value >> forceValueWith (inMemory Nothing <=< getVar) value

forceValueWith :: MonadSM m => (Variable -> m Value) -> Value -> m Value
forceValueWith load = \case
  v@(SReference _) -> do
    v' <- load (Constant v)
    case v' of
      SReference _ -> pure v' -- unset storage slot resolves to itself
      _ -> forceValueWith load v'
  SStruct n m -> SStruct n <$> traverse forceVar m
  STuple vs -> STuple <$> traverse forceVar vs
  SArray t vs -> SArray t <$> traverse forceVar vs
  SMap k v m -> SMap k v <$> traverse forceVar m
  v -> pure v
  where
    forceVar var = Constant <$> (load var >>= forceValueWith load)

getIntEither :: MonadSM m => Variable -> m (Either Value Integer)
getIntEither p = getIntValEither <$> getVar p

getIntValEither :: Value -> Either Value Integer
getIntValEither v' = case toNull v' of
  SIntegral s -> Right s
  SNULL -> Right 0
  v -> Left v

getInt :: MonadSM m => Variable -> m Integer
getInt = either ((throw . TypeError "getInt") . T.unpack . renderValueShallow) pure <=< getIntEither

getIntVal :: MonadSM m => Value -> m Integer
getIntVal = either ((throw . TypeError "getIntVal") . T.unpack . renderValueShallow) pure . getIntValEither

int :: MonadSM m => Value -> m Integer
int = getIntVal

getRealNum :: MonadSM m => Variable -> m (Either Integer Decimal)
getRealNum p = do
  v <- getVar p
  case toNull v of
    SIntegral s -> return $ Left s
    SDecimal s -> return $ Right s
    SNULL -> return $ Left 0
    _ -> throw (TypeError "getRealNum" $ format (p, renderValueShallow v))

getBool :: MonadSM m => Variable -> m Bool
getBool = getBoolVal <=< getVar

getBoolVal :: MonadSM m => Value -> m Bool
getBoolVal v' = case toNull v' of
  SBool b -> return b
  SIntegral _ -> return True -- integer is guaranteed to not be 0
  SNULL -> return False
  v -> throw (TypeError "getBool" $ T.unpack (renderValueShallow v))

getAddress :: MonadSM m => Variable -> m Address
getAddress = getAddressVal <=< getVar

getAddressVal :: MonadSM m => Value -> m Address
getAddressVal v' = case toNull v' of
  SIntegral i -> pure $ fromIntegral i
  SAddress a _ -> pure a
  SContract _ a -> pure a
  SString s -> case readMaybe s of
    Nothing -> throw (TypeError "getAddress" s)
    Just a -> pure a
  -- An address takes 20 bytes; decoding fewer is a Haskell error, not a revert.
  SBytes b
    | BC.length b < 20 -> throw (TypeError "getAddress" "fewer than 20 bytes")
    | otherwise -> pure $ addressFromByteString b
  SNULL -> pure 0
  v -> throw (TypeError "getAddress" $ T.unpack (renderValueShallow v))

getString :: MonadSM m => Variable -> m String
getString = getStringVal <=< getVar

getStringVal :: MonadSM m => Value -> m String
getStringVal v' = case toNull v' of
  SString s -> pure s
  SBytes b -> case decodeUtf8' b of
    Left _ -> pure $ BC.unpack b
    Right r -> pure $ T.unpack r
  SNULL -> pure ""
  v -> throw (TypeError "getString" $ T.unpack (renderValueShallow v))

getBytes :: MonadSM m => Variable -> m BC.ByteString
getBytes = getBytesVal <=< getVar

getBytesVal :: MonadSM m => Value -> m BC.ByteString
getBytesVal v' = case toNull v' of
  SIntegral i -> pure $ integer2Bytes i
  SAddress a _ -> pure $ addressToByteString a
  SContract _ a -> pure $ addressToByteString a
  SString s -> case B16.decode $ BC.pack s of
    Right r -> pure r
    _ -> pure . encodeUtf8 $ T.pack s
  SBytes b -> pure b
  SNULL -> pure BC.empty
  v -> throw (TypeError "getAddress" $ T.unpack (renderValueShallow v))

-- | delete: a place in storage is cleared; a memory variable is given the
-- initial value of its type.
deleteVar :: MonadSM m => Variable -> m ()
deleteVar variable = storageCopyForkActive >>= \case
  False -> deleteBeforeCopyRules variable
  True -> deleteByType variable

-- | How delete worked before 'storageCopyForkActive': one slot of storage was
-- cleared, and nothing else could be deleted. Kept only so that blocks before
-- the fork replay as they ran.
deleteBeforeCopyRules :: MonadSM m => Variable -> m ()
deleteBeforeCopyRules (Constant (SReference path)) = do
  cci <- getCurrentCallInfo
  let ro = readOnly cci
      addr = currentAddress cci
  when ro $ throw (InvalidWrite "Invalid delete during read-only access" $ "addr: " ++ format addr ++ ", path: " ++ format path)
  markDiffForAction addr path $ MS.BDefault
  Metered.storageWrite path (basicSize MS.BDefault)
  putSolidStorageKeyVal' addr path $ MS.BDefault
deleteBeforeCopyRules v = throw (UnsupportedFeature "delete of a local variable" $ format v)

deleteByType :: MonadSM m => Variable -> m ()
deleteByType variable = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  let deleteStorage path fallback = do
        recursive <- recursiveDeleteForkActive
        declared <- storageValueType path
        case declared <|> fallback of
          Just t | recursive -> clearStorage cc contract t path
          _ -> writeSlot path MS.BDefault
  case variable of
    Constant (SReference path) -> deleteStorage path Nothing
    TypedVariable t (Constant (SReference path)) -> deleteStorage path (Just t)
    TypedVariable t inner -> notAPlace inner >> (setVar inner =<< createDefaultValueWith visit cc contract t)
    Variable t _ | t /= undeterminedType -> notAPlace variable >> (setVar variable =<< createDefaultValueWith visit cc contract t)
    Variable _ _ -> notAPlace variable >> (setVar variable . defaultOfKind =<< getVar variable)
    _ -> throw (UnsupportedFeature "delete of a constant" $ format variable)
  where
    -- delete assigns to the variable; a storage reference cannot be assigned a new value.
    notAPlace held = weakGetVar held >>= \case
      SReference _ -> throw (TypeError "delete of a storage reference" "delete what it refers to instead")
      _ -> pure ()
    defaultOfKind = \case
      SIntegral _ -> SInteger 0
      SBool _ -> SBool False
      SAddress _ payable -> SAddress 0 payable
      SString _ -> SString ""
      SBytes _ -> SBytes BC.empty
      SDecimal _ -> SDecimal 0
      SEnumVal name member _ -> SEnumVal name member 0
      SContract name _ -> SContract name 0
      SArray t _ -> SArray t V.empty
      SMap k v _ -> SMap k v M.empty
      _ -> SNULL

-- | Trace/debug text for a value: force it, then use the one renderer.
showSM :: MonadSM m => Value -> m String
showSM = fmap (T.unpack . renderValue) . forceValueWith displayValue
  where
    displayValue (Constant (SReference key)) = do
      address <- getCurrentAddress
      basic <- getSolidStorageKeyVal' address key
      pure $ case basic of
        MS.BDefault -> SReference key
        _ -> fromBasic basic
    displayValue variable = weakGetVar variable
