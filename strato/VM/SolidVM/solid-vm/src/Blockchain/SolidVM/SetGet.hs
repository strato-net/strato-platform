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
    storageCopyForkActive,
    memoryCopy,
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
import Blockchain.Forks (isStorageCopyForkActive)
import qualified Blockchain.EthConf.Model as Conf
import Blockchain.Strato.Model.Address
import Control.Monad
import Control.Applicative ((<|>))
import Control.Lens ((^.))
import Control.Monad.IO.Class
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Base16 as B16
import qualified Data.ByteString.UTF8 as UTF8
import Data.Decimal
import qualified Data.Map as M
import Data.Maybe (fromMaybe)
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
setVar (Variable _ var) val = Metered.localWrite >> (liftIO . writeIORef var =<< memoryValue val)
setVar (TypedVariable t var) val = enforceUnsignedType t val >>= setVar var

-- | A value as memory holds it. An array built from plain values is given a
-- cell per element before it is stored, so that every name it is then assigned
-- to refers to the same elements. Nothing is done before
-- 'memoryReferenceForkActive'.
memoryValue :: MonadSM m => Value -> m Value
memoryValue value = case value of
  SArray t cells | Just first <- cells V.!? 0, plain first -> memoryReferenceForkActive >>= \case
    True -> SArray t <$> traverse (\cell -> if plain cell then createVar =<< plainValue cell else pure cell) cells
    False -> pure value
  _ -> pure value
  where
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
storageValueType (MS.StoragePath pieces) = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  qualifies <- storageCopyForkActive
  let descend _ t [] = Just t
      descend owner (SVMType.UserDefined _ actual) rest = descend owner actual rest
      descend owner (SVMType.Mapping _ key element _ _) (MS.Index index : rest) = do
        case (key, readMaybe $ BC.unpack index :: Maybe Integer) of
          (SVMType.Int (Just False) _, Just n) | n < 0 -> throw (ArithmeticException "unsigned mapping key underflow" (show n))
          _ -> pure ()
        descend owner element rest
      descend owner (SVMType.Array element _) (MS.Index _ : rest) = descend owner element rest
      descend _ (SVMType.Array _ _) [MS.Field "length"] = Just (SVMType.Int Nothing Nothing)
      descend owner (SVMType.Struct _ name) rest = descend owner (SVMType.UnknownLabel name) rest
      descend _ (SVMType.UnknownLabel name) rest | prefix : names <- T.splitOn "." name, not (null names), Just ct <- M.lookup prefix (cc ^. CC.contracts) =
        descend ct (SVMType.UnknownLabel $ T.intercalate "." names) rest
      descend owner (SVMType.UnknownLabel name) (MS.Field field : rest) = do
        defs <- M.lookup name (owner ^. CC.structs) <|> M.lookup name (cc ^. CC.flStructs)
        typ <- lookup (stringToLabel $ BC.unpack field) [(n, CC.fieldTypeType f) | (n, f, _) <- defs]
        descend owner (named owner typ) rest
      descend _ _ _ = Nothing
      named owner t = if qualifies then qualify owner t else t
      -- From the storage-copy fork, a struct or enum another contract declares,
      -- named as the current contract names it.
      qualify owner t = case t of
        SVMType.UnknownLabel n
          | owner ^. CC.contractName /= contract ^. CC.contractName,
            M.member n (owner ^. CC.structs) || M.member n (owner ^. CC.enums) ->
              SVMType.UnknownLabel (owner ^. CC.contractName <> "." <> n)
        SVMType.Array element size -> SVMType.Array (qualify owner element) size
        SVMType.Mapping dynamic key element a b -> SVMType.Mapping dynamic key (qualify owner element) a b
        _ -> t
  case pieces of
    MS.Field name : rest -> do
      let root = stringToLabel $ BC.unpack name
      -- From the storage-copy fork, a library function's storage parameter
      -- resolves in the contract whose storage it names.
      owner <-
        if qualifies && not (M.member root (contract ^. CC.storageDefs))
          then fromMaybe contract <$> storageDeclarer root
          else pure contract
      pure $ do
        def <- M.lookup root (owner ^. CC.storageDefs)
        descend owner (named owner $ def ^. CC.varType) rest
    _ -> pure Nothing

storageCopyForkActive :: MonadSM m => m Bool
storageCopyForkActive = isStorageCopyForkActive . BlockHeader.number . Env.blockHeader <$> getEnv

-- | What reading an unwritten storage slot of the given type gives, from
-- 'isStorageCopyForkActive' on: a value type's zero. Before it, and for an
-- array, mapping or struct, whose slot stands for its members, the slot's
-- reference is read.
unwrittenValue :: MonadSM m => SVMType.Type -> m (Maybe Value)
unwrittenValue t = storageCopyForkActive >>= \case
  False -> pure Nothing
  True -> do
    contract <- getCurrentContract
    (_, cc) <- getCurrentCodeCollection
    pure $ storageZero contract cc t

-- | The zero of a value type, or Nothing for an array, mapping, struct or a
-- label that names no enum or contract here.
storageZero :: CC.Contract -> CC.CodeCollection -> SVMType.Type -> Maybe Value
storageZero contract cc t = case t of
  SVMType.Int {} -> Just $ defaultValue contract t
  SVMType.String {} -> Just $ defaultValue contract t
  SVMType.Bytes {} -> Just $ defaultValue contract t
  SVMType.Decimal -> Just $ defaultValue contract t
  SVMType.Bool -> Just $ defaultValue contract t
  SVMType.Address {} -> Just $ defaultValue contract t
  SVMType.Contract name -> Just $ SContract name 0
  SVMType.UserDefined _ actual -> storageZero contract cc actual
  SVMType.Enum _ name _ -> enumZero name
  SVMType.UnknownLabel name -> enumZero name <|> (SContract name 0 <$ M.lookup name (cc ^. CC.contracts))
  _ -> Nothing
  where
    enumZero name = do
      let (owner, inner) = labelOwner contract cc name
      (firstValue : _, _) <- M.lookup inner (owner ^. CC.enums) <|> M.lookup inner (cc ^. CC.flEnums)
      pure $ SEnumVal inner firstValue 0

-- | The name and field names of a struct type, or Nothing for any other type.
storageStruct :: CC.Contract -> CC.CodeCollection -> SVMType.Type -> Maybe (SolidString, [SolidString])
storageStruct contract cc t = case t of
  SVMType.Struct _ name -> fields name
  SVMType.UnknownLabel name -> fields name
  _ -> Nothing
  where
    fields name =
      let (owner, inner) = labelOwner contract cc name
       in (name,) . map (\(f, _, _) -> f) <$> (M.lookup inner (owner ^. CC.structs) <|> M.lookup inner (cc ^. CC.flStructs))

-- | A storage array or struct read into a new memory value, element by element
-- and field by field, as Solidity copies storage to memory; any other slot as
-- 'getVar' reads it. A fixed-size array copies its declared size. Each member
-- costs 1 gas, as a memory value's default does, so members with nothing to
-- read in storage still pay.
memoryCopy :: MonadSM m => MS.StoragePath -> m Value
memoryCopy path = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  let member piece = chargeBuiltinGas 1 >> (createVar =<< memoryCopy (path `MS.snoc` piece))
  storageValueType path >>= \case
    Just (SVMType.Array element size) -> do
      len <- maybe (getInt (Constant $ SReference $ path `MS.snoc` MS.Field "length")) (pure . toInteger) size
      SArray element . V.fromList <$> forM [0 .. len - 1] (member . MS.Index . BC.pack . show)
    Just t | Just (name, fields) <- storageStruct contract cc t ->
      SStruct name . M.fromList <$> forM fields (\f -> (f,) <$> member (MS.Field . BC.pack $ labelToString f))
    _ -> getVar (Constant $ SReference path)

-- | The contract that declares a label written Owner.Name, and the name within
-- it. Any other label belongs to the current contract.
labelOwner :: CC.Contract -> CC.CodeCollection -> SolidString -> (CC.Contract, SolidString)
labelOwner contract cc name = case T.splitOn "." name of
  prefix : rest | not (null rest), Just owner <- M.lookup prefix (cc ^. CC.contracts) -> (owner, T.intercalate "." rest)
  _ -> (contract, name)

setVal :: MonadSM m => Value -> Value -> m ()
-- If val is a simple value, assign it. If it
-- is deeper, read the subfields and assign to their adjustment

setVal (SUserDefined a _ _) (SUserDefined _ _ _) =
  throw (UnsupportedFeature "user defined type assignment" (labelToString a))
setVal (SReference dst) (SReference src) = storageCopyForkActive >>= \case
  True -> do
    contract <- getCurrentContract
    (_, cc) <- getCurrentCodeCollection
    storageValueType src >>= \case
      Just t
        | Just _ <- storageZero contract cc t -> setVal (SReference dst) =<< getVar (Constant $ SReference src)
        | Just (_, fields) <- storageStruct contract cc t -> forM_ fields $ \f -> do
            let field path = path `MS.snoc` MS.Field (BC.pack $ labelToString f)
            setVal (SReference $ field dst) =<< getVar (Constant $ SReference $ field src)
      Just (SVMType.Array _ (Just size)) -> copyElements $ toInteger size
      _ -> copyArray
  False -> copyArray
  where
    copyArray = do
      len <- getInt (Constant $ SReference $ src `MS.snoc` MS.Field "length")
      setVal (SReference $ dst `MS.snoc` MS.Field "length") $ SInteger len
      copyElements len
    copyElements len =
      forM_ [0 .. len - 1] $ \i -> do
        let i' = BC.pack $ show i
        setVal (SReference $ dst `MS.snoc` MS.Index i')
          =<< getVar (Constant $ SReference $ src `MS.snoc` MS.Index i')
setVal (SReference dst) (SStruct _ fs) = do
  forM_ (M.toList fs) $ \(f, var) -> do
    setVal (SReference $ dst `MS.snoc` MS.Field (BC.pack $ labelToString f)) =<< weakGetVar var
setVal (SReference dst) (SArray _ fs) = do
  let len = length fs
  setVal (SReference $ dst `MS.snoc` MS.Field "length") $ SInteger $ fromIntegral len
  forM_ [0 .. len - 1] $ \i -> do
    let i' = BC.pack $ show i
    elementVal <- getVar $ fs V.! i
    setVal (SReference $ dst `MS.snoc` MS.Index i') elementVal
setVal (STuple dstVector) (STuple srcVector) =
  if V.length dstVector /= V.length srcVector
    then throw (TypeError "you are trying to set the value of a tuple to another tuple of the wrong length:\n" (format (V.toList dstVector) ++ "\n" ++ format (V.toList srcVector)))
    else do
      let zipped = V.zip dstVector srcVector
      --We get the values first so in the case of (x,y) = (y,x) we can still set the variables to the correct values
      zipped' <- forM zipped $ \(dstItem, srcItemVar) -> do
        srcItemVal <- getVar srcItemVar
        return (dstItem, srcItemVal)
      forM_ zipped' $ \(dstItem, srcItemVal) -> do
        setVar dstItem srcItemVal
setVal dst@(SReference path) src = do
  checked <- storageValueType path >>= maybe (pure src) (`enforceUnsignedType` src)
  cci <- getCurrentCallInfo
  let ro = readOnly cci
      addr = currentAddress cci
  when ro $ throw (InvalidWrite "Invalid write during read-only access" $ "src: " ++ T.unpack (renderValueShallow src) ++ ", dst: " ++ T.unpack (renderValueShallow dst))
  basicSrc <- case checked of
    SString s -> pure . Just . MS.BString . UTF8.fromString $ s
    _ -> do
      currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
      pure $ toBasic currentBlockNum checked
  case basicSrc of
    Nothing -> throw (TypeError "non basic solidity type cannot be stored atomically" $ T.unpack (renderValueShallow src))
    Just b -> do
      Metered.storageWrite path (basicSize b)
      markDiffForAction addr path b
      putSolidStorageKeyVal' addr path b
setVal (SIntegral dst) (SIntegral _) = throw (ImmutableError "Cannot assign immutable or constants after assigned ->" (show dst)) -- typeError "Cannot assign immutables after assigned" ("src = " ++ show src ++ ", dst = " ++ show dst)
setVal (SNULL) _ = return ()
setVal dst src = throw (TypeError "unknown case called in setVal (Probably tried to change the value of a constant):" ("src = " ++ T.unpack (renderValueShallow src) ++ ", dst = " ++ T.unpack (renderValueShallow dst)))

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
getVar (Constant (SReference key)) = do
  ca <- currentAddress <$> getCurrentCallInfo
  stored <- getStorageValue ca key
  typ <- storageValueType key
  value <- case (stored, typ) of
    (SReference _, Just t) -> fromMaybe stored <$> unwrittenValue t
    _ -> pure stored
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
          v <- getVar var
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
getVar (Variable _ v) = liftIO $ readIORef v
getVar (TypedVariable t v) = do
  value <- getVar v
  case value of
    SArray _ _ -> pure value
    SMap _ _ _ -> pure value
    SStruct _ _ -> pure value
    _ -> enforceUnsignedType t value

-- | Fully evaluate a value: every nested cell and storage reference is
-- resolved, so the result holds only 'Constant's and can leave the VM.
forceValue :: MonadSM m => Value -> m Value
forceValue value = chargeNested value >> forceValueWith getVar value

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

deleteVar :: MonadSM m => Variable -> m ()
deleteVar (Constant (SReference path)) = do
  cci <- getCurrentCallInfo
  let ro = readOnly cci
      addr = currentAddress cci
  when ro $ throw (InvalidWrite "Invalid delete during read-only access" $ "addr: " ++ format addr ++ ", path: " ++ format path)
  markDiffForAction addr path $ MS.BDefault
  Metered.storageWrite path (basicSize MS.BDefault)
  putSolidStorageKeyVal' addr path $ MS.BDefault
deleteVar v = throw (UnsupportedFeature "delete of a local variable" $ format v)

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
