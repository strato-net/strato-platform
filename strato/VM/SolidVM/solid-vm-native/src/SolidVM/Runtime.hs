{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}

module SolidVM.Runtime (compiledContract, compiledFunction, compiledConstructor, withCallArguments, runAction, getCodeAndCollection, internalFrame, messageSignature, messageArguments, callContract, dynamicEquals, logValues, encodeArguments, hashInput, createCode, derive, createContract, legacyChainedAssignment, copyStorage, copyReference, emitContractEvent, previousBlock, proposer) where

import SolidVM.Model.Storable (StoragePath)
import Blockchain.Data.RLP (RLPObject)
import qualified Data.ByteString as B
import qualified Control.Monad.Change.Modify as Mod
import {-# SOURCE #-} qualified SolidVM.Blockchain as Blockchain
import qualified Blockchain.SolidVM.Builtins.Control.Metered as Control
import qualified Blockchain.SolidVM.Builtins.Events.Metered as Events
import qualified Blockchain.SolidVM.Builtins.Operators.Metered as Operators
import qualified Blockchain.SolidVM.Builtins.Size as Size
import Blockchain.SolidVM.Builtins.Size.Values (valueSize)
import Blockchain.SolidVM.CodeCollectionDB (ParseOptions (..))
import qualified Blockchain.SolidVM.Environment as Env
import Blockchain.SolidVM.Exception
import Blockchain.SolidVM.SM hiding (action, getCodeAndCollection)
import Blockchain.Strato.Model.Address (Address)
import Blockchain.Strato.Model.Keccak256 (Keccak256)
import Control.Lens ((^.))
import Control.Monad
import qualified SolidVM.Core as N
import qualified SolidVM.Compile as N
import qualified Data.Cache.LRU as LRU
import Data.IORef
import Data.Type.Equality ((:~:) (Refl))
import qualified Data.Map.Strict as M
import qualified Data.Text as T
import qualified Data.Vector as V
import qualified SolidVM.Model.CodeCollection as CC
import SolidVM.Model.Value
import System.IO.Unsafe (unsafePerformIO)
import System.Mem.StableName (StableName, makeStableName)
import UnliftIO (bracket, catch, liftIO, onException, throwIO)
import SolidVM.Values
import SolidVM.Storage (forceValue, fromBasic, getVar, setVar, showSM)
import SolidVM.Solidity.Parse.UnParser (unparseStatement)
import qualified Blockchain.SolidVM.Builtins.ABI.Values as ABI
import Blockchain.Data.ProposalFacts

getCodeAndCollection :: Address -> SM (CC.Contract, Keccak256, CC.CodeCollection)
getCodeAndCollection = getCodeAndCollectionWithTypeCheck False

{-# NOINLINE compilationCache #-}
compilationCache :: IORef (LRU.LRU (Keccak256, Bool, Bool, Bool, Bool, T.Text) (StableName CC.CodeCollection, Either SolidException N.CompiledContract))
compilationCache = unsafePerformIO $ newIORef $ LRU.newLRU (Just 128)

-- Admit the whole contract before executing any entry. Cache failures as well.
-- An entry is used only for the collection it was compiled from: once the
-- collection is recompiled, for a changed import say, so is the contract.
compiledContract :: Address -> Keccak256 -> CC.CodeCollection -> CC.Contract -> SM N.CompiledContract
compiledContract = compiledContractFor False

-- The variable type fork applies at creation. Stored contracts remain callable.
compiledContractFor :: Bool -> Address -> Keccak256 -> CC.CodeCollection -> CC.Contract -> SM N.CompiledContract
compiledContractFor creating codeAddress hsh cc contract = do
  typed <- usesTypedHashes codeAddress
  copies <- storageCopyForkActive
  opts <- parseOptionsForCurrentBlock
  let keepTypes = creating && parseVariablesKeepTypes opts
      key = (hsh, parseLegacyOperatorPrecedence opts, keepTypes, typed, copies, contract ^. CC.contractName)
      context = T.unpack $ contract ^. CC.contractName
      compilationFailure errors =
        let details = T.unpack $ T.intercalate "; " $ map (N.showErr . snd) errors
         in if any ((== N.Internal) . N.eKind . snd) errors then InternalError (context ++ ": " ++ details)
            else if any ((== N.Unsupported) . N.eKind . snd) errors then UnsupportedFeature context details
            else TypeError context details
  cached <- liftIO $ atomicModifyIORef' compilationCache $ LRU.lookup key
  collection <- liftIO $ makeStableName $! cc
  result <- case cached of
    Just (compiledFrom, value) | compiledFrom == collection -> pure value
    _ -> do
      let value = if N.hasDuplicateArities contract
            then Left $ InvalidArguments context "overloads with the same arity"
            else either (Left . compilationFailure) Right (N.compileForBlock keepTypes typed copies cc contract)
      liftIO $ atomicModifyIORef' compilationCache $ \cache -> (LRU.insert key (collection, value) cache, ())
      pure value
  either throwIO pure result

compiledFunction :: Address -> Keccak256 -> CC.CodeCollection -> CC.Contract -> T.Text -> CC.Func -> SM N.Fun
compiledFunction address hsh cc contract name selected = do
  compiled <- compiledContract address hsh cc contract
  let entryName = if M.member name (contract ^. CC.functions) then name else "fallback"
      key = entryName <> "/" <> T.pack (show (length (CC._funcArgs selected)))
  case M.lookup key (N.ccFuns compiled) of
    Just (Right fun) -> pure fun
    _ -> throwIO $ InternalError ("compiled function unavailable: " ++ T.unpack key)

compiledConstructor :: Address -> Keccak256 -> CC.CodeCollection -> CC.Contract -> SM N.Fun
compiledConstructor address hsh cc contract = do
  compiled <- compiledContractFor True address hsh cc contract
  case N.ccConstructor compiled of
    Right fun -> pure fun
    Left _ -> throwIO $ InternalError "compiled constructor unavailable"

runAction ::
  CC.CodeCollection -> CC.Contract -> T.Text -> N.Fun -> ValList -> [T.Text] -> SM (Maybe Value)
runAction cc contract name (N.Fun _ sig fun) values missing = do
  let ctx = N.mkCtx cc contract
  args <- convertArgs (N.cStorage ctx) missing sig values
  let messageValues = if N.variadicTail sig then
        let (fixed, remaining) = splitAt (N.sigArity sig - 1) values
         in fixed ++ [case remaining of [SVariadic vs] -> SVariadic vs; vs -> SVariadic vs]
        else values
  out <- withCallArguments name messageValues (N.callDyn sig fun args)
    `catch` (\(N.Revert message) -> throwIO (Require (Just (T.unpack message))))
  case out of
    [] -> pure Nothing
    [N.Dyn N.TUnit ()] -> pure Nothing
    [d] -> Just <$> toValue d
    ds -> Just . STuple . V.fromList . map Constant <$> traverse toValue ds

withCallArguments :: T.Text -> ValList -> SM a -> SM a
withCallArguments name values operation = bracket acquire restore (const operation)
  where
    acquire :: SM (Int, T.Text, ValList)
    acquire = do
      info <- getCurrentCallInfo
      depth <- getCallStackDepth
      Mod.modify_ (Mod.Proxy :: Mod.Proxy [CallInfo]) $ \stack -> pure $ case stack of
        current : rest -> current {currentFunctionName = name, currentArguments = values} : rest
        [] -> stack
      pure (depth, currentFunctionName info, currentArguments info)
    restore :: (Int, T.Text, ValList) -> SM ()
    restore (depth, previousName, previousArgs) =
      Mod.modify_ (Mod.Proxy :: Mod.Proxy [CallInfo]) $ \stack -> pure $
        let (nested, caller) = splitAt (max 0 (length stack - depth)) stack
         in nested ++ case caller of
              current : rest -> current {currentFunctionName = previousName, currentArguments = previousArgs} : rest
              [] -> []

messageSignature :: SM T.Text
messageSignature = currentFunctionName <$> getCurrentCallInfo

messageArguments :: SM [N.Dyn]
messageArguments = do
  info <- getCurrentCallInfo
  let ctx = N.mkCtx (codeCollection info) (currentContract info)
  traverse (valueDynAt (currentAddress info) (N.cStorage ctx)) (currentArguments info)

internalFrame :: T.Text -> N.Sig args r -> N.Fn args r -> N.Fn args r
internalFrame name sig fun = go sig fun []
  where
    callName = maybe name id (T.stripPrefix "super." name)
    go :: N.Sig as result -> N.Fn as result -> [N.Dyn] -> N.Fn as result
    go (N.SigCons (N.TAlias ty st) rest) action args = \value ->
      go rest (action value) (either (N.Dyn (N.TRef st)) (N.Dyn ty) value : args)
    go (N.SigCons ty rest) action args = \value -> go rest (action value) (N.Dyn ty value : args)
    go signature@(N.SigNil _) action args = do
      values <- traverse toValue (reverse args)
      forked <- caughtFailureForkActive
      if forked then withCallArguments callName values action else do
        -- Historical catches discard the failed callee, not earlier successful calls.
        info <- getCurrentCallInfo
        depth <- getCallStackDepth
        withCallInfo (currentAddress info) (currentCodeAddress info)
          (currentContract info) callName (collectionHash info) (codeCollection info)
          M.empty (readOnly info) (isFreeFunction info)
          -- ForwardReturn carries a successful result; decode it before committing.
          (withCallArguments callName values (N.typedReturns signature action))
          `onException` trimCallStackToDepth depth

callContract :: N.CallKind -> Address -> T.Text -> [N.Dyn] -> Maybe N.SomeTy -> SM [N.Dyn]
callContract kind address name args expected = unwindLegacy $ do
  info <- getCurrentCallInfo
  let ctx = N.mkCtx (codeCollection info) (currentContract info)
      storageAddress = case kind of N.DelegateCall -> currentAddress info; _ -> address
  values <- traverse toValue args
  result <- Blockchain.call' (currentAddress info) address
    (case kind of N.Call -> CC.DefaultCall; N.RawCall -> CC.RawCall; N.DelegateCall -> CC.DelegateCall) name values
  case expected of
    Just (N.SomeTy N.TUnit) -> pure []
    Just (N.SomeTy ty) | not (isVariadic ty) -> case result of
      Just value -> N.retDyn ty <$> valueAsAt storageAddress (N.cStorage ctx) ty value
      Nothing -> throwIO $ N.Divergence "native external call returned no value"
    _ -> case result of
      Nothing -> pure [N.Dyn N.TUnit ()]
      Just SNULL -> pure [N.Dyn N.TUnit ()]
      Just value -> do
        (callee, _, collection) <- getCodeAndCollection address
        let calleeCtx = N.mkCtx collection callee
        case value of
          STuple xs -> traverse (valueDynAt storageAddress (N.cStorage calleeCtx) <=< weakGetVar) (V.toList xs)
          SVariadic vs -> do
            returnedValues <- traverse (valueDynAt storageAddress (N.cStorage calleeCtx)) vs
            pure $ case expected of
              Just (N.SomeTy N.TRaw) -> [N.Dyn N.TVariadic returnedValues]
              _ -> returnedValues
          _ -> (: []) <$> valueDynAt storageAddress (N.cStorage calleeCtx) value

dynamicEquals :: N.Dyn -> N.Dyn -> SM Bool
dynamicEquals (N.Dyn N.TRaw [a]) b = dynamicEquals a b
dynamicEquals a (N.Dyn N.TRaw [b]) = dynamicEquals a b
dynamicEquals a@(N.Dyn t x) b@(N.Dyn u y)
  | Just Refl <- N.tyEq t u, Just N.Dict <- N.equalityDict t = do
      Operators.comparison (Size.gasSize a) (Size.gasSize b)
      pure $! x == y
  | otherwise = do
      -- Mixed types follow the interpreter's equality rules, not cast rules.
      lhs <- toValue a
      rhs <- toValue b
      Operators.comparison (valueSize lhs) (valueSize rhs)
      info <- getCurrentCallInfo
      pure $! valEquals (currentContract info) (codeCollection info) lhs rhs

logValues :: [N.Dyn] -> SM ()
logValues args = Control.logValues (showSM <=< forceValue) =<< traverse toValue args

encodeArguments :: Bool -> [N.Dyn] -> SM B.ByteString
encodeArguments packed args = do
  values <- traverse toValue args
  (if packed then ABI.abiEncodePacked else ABI.abiEncode) values

createCode :: Maybe N.Dyn -> T.Text -> T.Text -> [N.Dyn] -> SM Address
createCode salt name source args = unwindLegacy $ do
  saltValue <- traverse toValue salt
  values <- traverse toValue args
  Blockchain.createCode saltValue name source values

-- | keccak256 input as the interpreter builds it: raw bytes, or the RLP of the
-- values with storage references read as the interpreter reads them.
hashInput :: [N.Dyn] -> SM (Either B.ByteString RLPObject)
hashInput args = do
  values <- traverse (getVar . Constant <=< toValue) args
  case values of
    [SBytes bs] -> pure (Left bs)
    _ -> Right . rlpEncodeValues <$> rlpForkValues values

derive :: Address -> T.Text -> T.Text -> [N.Dyn] -> SM Address
derive creator salt name args = Blockchain.derive creator salt name =<< traverse (getVar . Constant <=< toValue) args

createContract :: T.Text -> Maybe (SM N.Dyn) -> SM [N.Dyn] -> SM Address
createContract name salt args = unwindLegacy $
  Blockchain.createContractValues name ((>>= toValue) <$> salt) (traverse toValue =<< args)

legacyChainedAssignment :: N.Ty t -> SM StoragePath -> SM StoragePath -> SM (Either StoragePath t) -> SM ()
legacyChainedAssignment t dst src rhs = do
  N.chargeGas 1
  held <- getVar . Constant . SReference =<< src
  target <- dst
  setVar (Constant (SReference target)) held
  setVar (Constant held) . either SReference (fromBasic . N.toBasic t) =<< rhs

copyStorage :: StoragePath -> StoragePath -> SM ()
copyStorage destination source = setVar (Constant $ SReference destination) =<< getVar (Constant $ SReference source)

-- A retained reference is already the result of a read. Do not read the slot again.
copyReference :: StoragePath -> StoragePath -> SM ()
copyReference destination source = setVar (Constant $ SReference destination) (SReference source)

emitContractEvent :: T.Text -> T.Text -> [(T.Text, N.Dyn)] -> SM ()
emitContractEvent contractName event fields = do
  (_, collection) <- getCurrentCodeCollection
  contract <- maybe (throwIO (MissingType "event contract" (T.unpack contractName))) pure $ M.lookup contractName (collection ^. CC.contracts)
  info <- getCurrentCallInfo
  let annotation = maybe (CC._contractContext contract) CC._funcContext $
        M.lookup (currentFunctionName info) (currentContract info ^. CC.functions)
  values <- traverse (eventValue . snd) fields
  values' <- traverse forceValue values
  Events.emit forceValue True contract (unparseStatement (CC.EmitStatement event [] annotation)) event values'
  where
    eventValue (N.Dyn (N.TRef (N.SScalar (N.SomeTy t))) path) =
      N.readScalarCopy t path >>= either (const (pure SNULL)) (toValue . N.Dyn t)
    eventValue value = toValue value

previousBlock :: SM (Address, Address, Integer)
previousBlock = do
  facts <- Blockchain.getPrevBlockFacts
  pure (pfProposer facts, pfIntendedProposer facts, pfRound facts)

proposer :: SM Address
proposer = Env.proposer <$> getEnv

-- Before atomic catches, native calls themselves unwind unfinished frames.
-- After activation, attempt owns the boundary and must see those frames.
unwindLegacy :: SM a -> SM a
unwindLegacy operation = do
  forked <- caughtFailureForkActive
  if forked then operation else do
    depth <- getCallStackDepth
    operation `catch` (\(e :: SolidException) -> trimCallStackToDepth depth >> throwIO e)
