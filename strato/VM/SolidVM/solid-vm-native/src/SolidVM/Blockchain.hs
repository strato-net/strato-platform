{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE TypeSynonymInstances #-}
{-# LANGUAGE UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# OPTIONS_GHC -fno-warn-orphans #-}

{-# HLINT ignore "Use if" #-}

module SolidVM.Blockchain
  ( SolidVMBase,
    call,
    create,
    callReturnEnv,
    createReturnEnv,
    constructorFrame, initializeDefaults,
    call', createContractValues, createCode, selfdestruct, derive, getPrevBlockFacts,
  )
where

import Control.Exception (throw)
import Blockchain.Data.AddressStateDB
import Blockchain.Data.BlockHeader (BlockHeader)
import qualified Blockchain.Data.BlockHeader as BlockHeader
import Blockchain.Data.ExecResults
import Blockchain.Forks (isOverloadDispatchForkActive)
import qualified Control.Monad.Composable.StateDB as MP
import Blockchain.SolidVM.CodeCollectionDB
import qualified Blockchain.SolidVM.Environment as Env
import Blockchain.SolidVM.Exception
import Blockchain.SolidVM.GasInfo
import Blockchain.SolidVM.Metrics (recordCall)
import qualified Blockchain.SolidVM.Builtins.Operations.Metered as Metered
import Blockchain.SolidVM.Builtins.Size.Values (ValueArguments (..))
import qualified Blockchain.SolidVM.Builtins.Contracts.Metered as ContractBuiltins
import Blockchain.SolidVM.SM hiding (action)
import qualified SolidVM.Core as N
import SolidVM.Storage
import SolidVM.Values
import SolidVM.Solidity.StaticAnalysis.Typechecker (argumentOrigin)
import SolidVM.Gas
import qualified SolidVM.Runtime as Runtime
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Code
import SolidVM.Model.Delta
import SolidVM.Model.Event
import Blockchain.Strato.Model.Gas
import Blockchain.Strato.Model.Keccak256
import Blockchain.Stream.Action (Action)
import Blockchain.VMContext
import Blockchain.EthConf (ethConf)
import qualified Blockchain.EthConf.Model as Conf
import Control.Applicative
import Control.Lens hiding (Context, assign, from, to, uncons, unsnoc)
import Control.Monad
import qualified Control.Monad.Change.Alter as A
import qualified Control.Monad.Change.Modify as Mod
import Data.Bool (bool)
import qualified Data.ByteString.Base16 as B16
import qualified Data.ByteString.Char8 as BC
import Data.Foldable (for_, toList)
import Data.List
import qualified Data.Map as M
import Data.Maybe
import qualified Data.Sequence as Q
import qualified Data.Set as S
import Data.Source
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as DT
import Data.Traversable
import qualified Data.Vector as V
import Blockchain.Data.BlockSummary (BlockSummary (..))
import Blockchain.Data.ProposalFacts
import qualified SolidVM.Model.CodeCollection as CC
import SolidVM.Model.SolidString
import qualified SolidVM.Model.Storable as MS
import qualified SolidVM.Model.Type as SVMType
import SolidVM.Model.Value
import SolidVM.Solidity.Parse.ParserTypes
import qualified SolidVM.Solidity.Parse.Fast.Parser as Fast
import SolidVM.Solidity.Parse.UnParser (unparseExpression)
import qualified Text.Colors as C
import Text.Format
import Text.Tools
import UnliftIO hiding (assert)

type SolidVMBase m = (m ~ ContextM)

onTraced :: Monad m => m () -> m ()
onTraced = when (Conf.svmTrace (Conf.debugConfig ethConf))

-- TL;DR Use onTracedSM whenever you have a showSM in a trace over onTraced
-- Full: In some onTraced logging statements we called showSM. Through a series
-- of function calls (showSM -> getVar -> getSolidStorageKeyVal'
-- -> getRawStorageKeyVal' -> getRawStorageKeyValMC -> lookupWithDefault
-- -> genericLookupRawStorageDB) we end up calling genericLookupRawStorageDB.
-- This adds default values to the MP Trie whenever we lookup a nonexistant
-- value in our DB. THIS IS PROBLOMATIC, we are adding somthing to the MP Trie
-- (and therefore changing the stateroot) for just having a logging statement!
-- TODO: Do not add default values to RawStorageDBs for SolidVM > 3.
onTracedSM :: Monad m => CC.Contract -> m () -> m ()
onTracedSM _ = when (Conf.svmTrace (Conf.debugConfig ethConf))

create ::
  SolidVMBase m =>
  BlockHeader ->
  Address ->
  Address ->
  Address ->
  Gas ->
  Address ->
  Code ->
  Keccak256 ->
  Text ->
  [Text] ->
  m ExecResults
--create isRunningTests' isHomestead preExistingSuicideList b callDepth sender origin
--       value gasPrice availableGas newAddress initCode txHash chainId metadata =
create blockData sender' origin' proposer' availableGas newAddress code txHash' contractName argsStrings = do
  snd <$> createReturnEnv blockData sender' origin' proposer' availableGas newAddress code txHash' contractName argsStrings

createReturnEnv ::
  SolidVMBase m =>
  BlockHeader ->
  Address ->
  Address ->
  Address ->
  Gas ->
  Address ->
  Code ->
  Keccak256 ->
  Text ->
  [Text] ->
  m (Env.Environment, ExecResults)
createReturnEnv blockData sender' origin' proposer' availableGas newAddress code txHash' contractName argsStrings = do
  isRunningTests <- checkIfRunningTests

  let Code initCode=code

  let env' =
        Env.Environment
          { Env.blockHeader = blockData,
            Env.sender = sender',
            Env.proposer = proposer',
            Env.origin = origin',
            Env.txHash = txHash',
            Env.src = Just code,
            Env.name = Just contractName,
            Env.runningTests = isRunningTests,
            Env.prevBlock = Nothing
          }
  let gasInfo' =
        GasInfo
          { _gasLeft = availableGas,
            _gasUsed = 0,
            _gasInitialAllotment = availableGas,
            _gasMetadata = ""
          }

  fmap (fmap $ either solidvmErrorResults id) . runSM (Just code) env' gasInfo' $ do

    opts <- parseOptionsForCurrentBlock
    (hsh, cc) <- codeCollectionFromSourceWith opts isRunningTests False $ DT.encodeUtf8 initCode
    rejectCodelessImports opts $ DT.encodeUtf8 initCode
    addNewCodeCollection hsh cc
    let eArgExps = traverse (Fast.parseArg initialParserState "") argsStrings
        !argExps = either ((throw . ParseError "create arguments") . show) id eArgExps
    argVals <- argsToVals argExps

    create' (parseTypedHashes opts) sender' newAddress hsh cc (textToLabel contractName) argVals

createContractValues :: SolidString -> Maybe (SM Value) -> SM ValList -> SM Address
createContractValues contractName' mSalt getArgs = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "Invalid contract creation during read-only access" $ "contractName: " ++ format contractName')
  creator <- getCurrentAddress
  (hsh, cc) <- getCurrentCodeCollection
  (newAddress, argVals) <- case mSalt of
    Nothing -> do
      address <- getNewAddress creator
      values <- getArgs
      pure (address, values)
    Just getSalt -> do
      salt <- getSalt
      values <- getArgs
      address <- getNewAddressWithSalt creator salt hsh =<< rlpForkValues (SString (labelToString contractName') : values)
      pure (address, values)
  typedHashes <- getCurrentCodeAddress >>= usesTypedHashes
  execResults <- create' typedHashes creator newAddress hsh cc contractName' argVals
  pure $ fromMaybe (throw (InternalError ("a call to create did not create an address: " ++ (maybe "no VM exception" (either displayException displayException) $ erException execResults)))) $ erNewContractAddress execResults

create' :: Bool -> Address -> Address -> Keccak256 -> CC.CodeCollection -> SolidString -> ValList -> SM ExecResults
create' typedHashes creator newAddress ch cc contractName' valList = withContractConstruction newAddress $ \deferPublication -> do

  let !contract' = fromMaybe (throw (MissingType "create'/contract" (labelToString contractName'))) (cc ^. CC.contracts . at contractName')
  -- $logInfoS "create': contract' " . T.pack $ show $ contract'
  -- $logInfoS "create': abstracts1' " . T.pack $ show $ abstracts'

  initializeAction newAddress

  A.adjustWithDefault_ (A.Proxy @AddressState) newAddress $ \newAddressState ->
    pure
      newAddressState
        { addressStateContractRoot = MP.emptyTriePtr,
          addressStateCodeHash = if deferPublication
            then addressStateCodeHash blankAddressState
            else SolidVMCode (labelToString contractName') ch
        }

  setHashVersion newAddress typedHashes

  -- get the gasLeft from the environment
  gasInfo <- getGasInfo
  multilineLog "create'/contract" $
    boringBox
      [ "Creating contract: ",
        "Address: " ++ (format newAddress),
        "Type: " ++ C.yellow (labelToString contractName'),
        "Gas allotment: " ++ (C.yellow $ show (_gasInitialAllotment gasInfo)),
        "Gas left: " ++ (C.red $ show (_gasLeft gasInfo))
      ]

  void . withCallInfo newAddress newAddress contract' "constructor" ch cc M.empty False False $ pure ()

  -- Materialize any storage references passed in by the creator — the new contract
  -- can't read the creator's storage, so we snapshot arrays/structs here.
  let constructorArgs = fromMaybe [] . fmap CC._funcArgs $ contract' ^. CC.constructor
  resolvedValList <- resolveArgRefs creator contract' cc constructorArgs valList

  -- Run the constructor
  ctor <- Runtime.compiledConstructor newAddress ch cc contract'
  withConstructorFrame creator newAddress ch cc contract' resolvedValList $ \values ->
    void $ Runtime.runAction cc contract' "constructor" ctor values []

  when deferPublication $
    A.adjustWithDefault_ (A.Proxy @AddressState) newAddress $ \addressState ->
      pure $ if addressStateCodeHash addressState == addressStateCodeHash blankAddressState
        then addressState {addressStateCodeHash = SolidVMCode (labelToString contractName') ch}
        else addressState

  onTraced $ liftIO $ putStrLn $ C.green $ "Done Creating Contract: " ++ show newAddress ++ " of type " ++ labelToString contractName'

  -- I'm showing these strings because I like them to be in quotes in the logs :)
  multilineLog "create'/versioning" $ boringBox ["Contract Name: " ++ (C.yellow (labelToString contractName'))]

  stakeEventSource <- Conf.stakeEventSourceAt (Conf.networkConfig ethConf) . BlockHeader.number . Env.blockHeader <$> getEnv

  finalEvs <- Mod.get (Mod.Proxy @(Q.Seq Event))
  finalAct <- Mod.get (Mod.Proxy @Action)
  let (newV, remV) = fromDelta . getDeltasFromEvents $ toList finalEvs
  return
    ExecResults
      { erRemainingTxGas = 0, --Just use up all the allocated gas for now....
        erRefund = 0,
        erReturnVal = Nothing,
        erTrace = [],
        erLogs = [],
        erEvents = toList finalEvs,
        erNewContractAddress = Just newAddress,
        erSuicideList = S.empty,
        erAction = Just finalAct,
        erException = Nothing,
        erPragmas = CC._pragmas cc,
        erNewValidators = newV,
        erRemovedValidators = remV,
        erStakeUpdates = getStakeDeltasFromEvents stakeEventSource $ toList finalEvs
      }

call ::
  SolidVMBase m =>
  BlockHeader ->
  Address ->
  Address ->
  Address ->
  Gas ->
  Address ->
  Keccak256 ->
  Text ->
  [Text] ->
  Maybe CC.FunctionCallType ->
  m ExecResults
--  call isRunningTests' isHomestead noValueTransfer preExistingSuicideList b callDepth receiveAddress
--       (Address codeAddress) sender value gasPrice theData availableGas origin txHash chainId metadata =
call blockData codeAddress sender' proposer' availableGas origin' txHash' funcName argsStrings mFuncCallType = do
  snd <$> callReturnEnv blockData codeAddress sender' proposer' availableGas origin' txHash' funcName argsStrings mFuncCallType

callReturnEnv ::
  SolidVMBase m =>
  BlockHeader ->
  Address ->
  Address ->
  Address ->
  Gas ->
  Address ->
  Keccak256 ->
  Text ->
  [Text] ->
  Maybe CC.FunctionCallType ->
  m (Env.Environment, ExecResults)
callReturnEnv blockData codeAddress sender' proposer' availableGas origin' txHash' funcName argsStrings mFuncCallType = do
  recordCall
  isRunningTests <- checkIfRunningTests
  let env' =
        Env.Environment
          { Env.blockHeader = blockData,
            Env.sender = sender',
            Env.origin = origin',
            Env.proposer = proposer',
            Env.txHash = txHash',
            Env.src = Nothing,
            Env.name = Nothing,
            Env.runningTests = isRunningTests,
            Env.prevBlock = Nothing
          }

  let gasInfo' =
        GasInfo
          { _gasLeft = availableGas,
            _gasUsed = 0,
            _gasInitialAllotment = availableGas,
            _gasMetadata = ""
          }

  fmap (fmap $ either solidvmErrorResults id) . runSM Nothing env' gasInfo' $ do
    --requireOriginCert origin'
    let -- maybeSrcLength = M.lookup "srcLength" =<< metadata
        -- !srcLength = maybe 0 (\sl -> read (T.unpack sl) :: Int) maybeSrcLength
        srcLength = 0
        !argExps = either ((throw . ParseError "call arguments") . show) id $
          traverse (Fast.parseArg (initialParserStateWithLength srcLength) "") argsStrings
    argVals <- argsToVals argExps

    maybeVal <-
      call' sender' codeAddress (fromMaybe CC.DefaultCall mFuncCallType) (textToLabel funcName) (map (argumentOrigin (const Nothing)) argExps) argVals

    finalAct <- Mod.get (Mod.Proxy @Action)
    finalEvs <- Mod.get (Mod.Proxy @(Q.Seq Event))
    let (newV, remV) = fromDelta . getDeltasFromEvents $ toList finalEvs
        stakeEventSource = Conf.stakeEventSourceAt (Conf.networkConfig ethConf) (BlockHeader.number blockData)

    return $
      ExecResults
        { erRemainingTxGas = 0, --Just use up all the allocated gas for now....
          erRefund = 0,
          erReturnVal = maybeVal,
          erTrace = [],
          erLogs = [],
          erEvents = toList finalEvs,
          erNewContractAddress = Nothing,
          erSuicideList = S.empty,
          erAction = Just $ finalAct,
          erException = Nothing, -- tells me if theres an exception
          erPragmas = [],
          erNewValidators = newV,
          erRemovedValidators = remV,
          erStakeUpdates = getStakeDeltasFromEvents stakeEventSource $ toList finalEvs
        }

call' ::
  Address ->
  Address ->
  CC.FunctionCallType ->
  SolidString ->
  [SVMType.ArgumentOrigin] ->
  ValList ->
  SM (Maybe Value)
call' from to' fnCalltype functionName origins valList = do
  overloadDispatch <- isOverloadDispatchForkActive . BlockHeader.number . Env.blockHeader <$> getEnv
  currentCall <- getCurrentCallInfoIfExists
  (isExternal, storageAddress, codeAddress) <- case fnCalltype of
    CC.DelegateCall -> return (True, from, to')
    CC.RawCall -> return (True, to', to')
    _ -> (from /= to', to',) <$> do
      if from == to'
        then case currentCall of
          Just callInfo -> pure $ currentCodeAddress callInfo
          _ -> pure to'
        else pure to'
  let shouldPushSender = bool False (fnCalltype /= CC.DelegateCall) isExternal
      currentReadOnly = maybe False readOnly currentCall
  (contract, hsh, cc) <- Runtime.getCodeAndCollection codeAddress

  unless (maybe False ((storageAddress ==) . currentAddress) currentCall) $
    initializeAction storageAddress

  let lookupFunction name
        | name == "<constructor>" = Just $ fromMaybe emptyFunction (contract ^. CC.constructor)
        | otherwise = M.lookup name (contract ^. CC.functions)
        where
          emptyFunction = CC.Func [] [] Nothing (Just []) Nothing False Nothing M.empty [] dummyAnnotation False []
          dummyAnnotation :: SourceAnnotation ()
          dummyAnnotation =
            SourceAnnotation
              { _sourceAnnotationStart =
                  SourcePosition
                    { _sourcePositionName = "",
                      _sourcePositionLine = 0,
                      _sourcePositionColumn = 0
                    },
                _sourceAnnotationEnd =
                  SourcePosition
                    { _sourcePositionName = "",
                      _sourcePositionLine = 0,
                      _sourcePositionColumn = 0
                    },
                _sourceAnnotationAnnotation = ()
              }

  let functionName' =
        case fnCalltype of
          CC.DefaultCall -> functionName
          _
            | not (T.any (== '(') functionName) -> functionName
            | otherwise -> case Fast.parseExternalCallArgs initialParserState "" (labelToText functionName) of
                Right (funcToCall, _) -> funcToCall
                _ -> functionName
      nullifyRefs (ts, v) = case v of
        Just ref@(SReference _) | isExternal -> do
          let retType = case ts of
                [(_, CC.IndexedType _ t _)] -> t
                _ -> SVMType.UnknownLabel ""
          resolved <- resolveArgRef storageAddress contract cc retType ref
          case resolved of
            -- Still an unresolved reference after loading — the slot is empty
            -- and the return type isn't an array/struct we could materialize.
            SReference _ -> pure $ Just SNULL
            v' -> pure $ Just v'
        _ -> pure v

      resolveArgs shouldResolve theFunction args
        | shouldResolve = resolveArgRefs from contract cc (CC._funcArgs theFunction) args
        | otherwise     = pure args

      -- Historically only the first declaration's visibility was checked.
      callable candidate = not isExternal || candidate ^. CC.funcVisibility `notElem` [Just CC.Private, Just CC.Internal]
      reachable declared = case filter callable (declared : CC._funcOverload declared) of
        first : others | overloadDispatch -> pure first {CC._funcOverload = others}
        _ | not overloadDispatch && callable declared -> pure declared
        _ -> throw (UnknownFunction "logFunctionCall" (labelToString functionName))

  f <- (nullifyRefs =<<) <$> case (lookupFunction functionName', fnCalltype) of
      -- Standard contract call
      (Just declared, CC.DefaultCall) -> do
        theFunction <- reachable declared
        resolvedValList <- resolveArgs shouldPushSender theFunction valList
        (target, values, validation) <-
          if not overloadDispatch || null (CC._funcOverload theFunction)
            then pure (theFunction, resolvedValList, if overloadDispatch then NeedsValidation origins else LegacyDirect origins)
            else validateFunctionArguments cc contract functionName' origins theFunction resolvedValList >>= \case
              Just (matched, vals) -> pure (matched, vals, validatedCallMode matched vals)
              Nothing -> pure (theFunction, resolvedValList, NeedsValidation origins)
        pure . bool id (pushSender from) shouldPushSender $
          runTheCallValidated validation storageAddress codeAddress contract functionName' hsh cc target values currentReadOnly False
      -- Handles .call() and .delegatecall() logic
      (Just declared, _) -> do
        theFunction <- reachable declared
        validateFunctionArguments cc contract functionName' origins theFunction valList >>= \case
          Just (theFunction', valList') -> do
            resolvedValList <- resolveArgs shouldPushSender theFunction' valList'
            let validation =
                  if fnCalltype == CC.DelegateCall && not shouldPushSender
                    then validatedCallMode theFunction valList'
                    else NeedsValidation []
            pure . bool id (pushSender from) shouldPushSender $
              runTheCallValidated validation storageAddress codeAddress contract functionName' hsh cc theFunction' resolvedValList currentReadOnly False
          _ -> case lookupFunction "fallback" of
            Just fallbackFunc -> do
              resolvedValList <- resolveArgs shouldPushSender fallbackFunc valList
              pure . bool id (pushSender from) shouldPushSender $
                runTheCall storageAddress codeAddress contract functionName' hsh cc fallbackFunc resolvedValList currentReadOnly False
            _ -> throw (UnknownFunction "logFunctionCall" (format (functionName, map renderValueShallow valList))) -- contract ^. CC.contractName)
      -- Maybe the function is actually a getter
      _ -> case M.lookup functionName $ contract ^. CC.storageDefs of
        Just CC.VariableDecl {..} | not (isExternal && _varVisibility /= Just CC.Public) -> do
          _ <- Runtime.compiledContract codeAddress hsh cc contract
          let checkIndices typ (v : vs) = case typ of
                SVMType.Mapping _ keyType valueType _ _ -> do
                  void $ coerceUnsignedValue contract cc keyType v
                  checkIndices valueType vs
                SVMType.Array valueType _ -> do
                  void $ coerceUnsignedValue contract cc (SVMType.Int (Just False) Nothing) v
                  checkIndices valueType vs
                _ -> pure ()
              checkIndices _ [] = pure ()
              checkedValue typ v
                | SReference _ <- v, SVMType.Int (Just False) _ <- typ = pure (SUnsigned 0)
                | otherwise = coerceUnsignedValue contract cc typ v
          checkIndices _varType valList
          let args' = fromMaybe [] $ case (_varType, valList) of
                ((SVMType.Array _ _), oa) -> for oa $ \case
                  SIntegral n -> Just . MS.Index . BC.pack $ show n
                  _ -> Nothing
                ((SVMType.Mapping _ _ _ _ _), oa) ->
                  traverse convertValueToStoragePathPiece oa
                _ -> Nothing
              returnType = \case
                SVMType.Array t _ -> returnType t
                SVMType.Mapping _ _ t _ _ -> returnType t
                t -> t
              handleStruct s path =
                for (resolveStruct cc contract s) $ \(_, _, fields) -> do
                  let fieldsToLoad = catMaybes $ (\(n, t) -> case t of
                          SVMType.Error{} -> Nothing
                          SVMType.Array{} -> Nothing
                          SVMType.Mapping{} -> Nothing
                          _ -> Just (n, t)
                        ) <$> fields
                  fieldVals <- for fieldsToLoad $ \(fieldName, typ) ->
                    getVar (Constant $ SReference $ path `MS.snoc` MS.Field (BC.pack $ labelToString fieldName)) >>= checkedValue typ
                  fieldVars <- traverse createVar fieldVals
                  pure . STuple $ V.fromList fieldVars
              handleSimple path = do
                v <- getVar $ Constant $ SReference path
                Just <$> checkedValue (returnType _varType) v
              typeTuple = [(Nothing, CC.IndexedType 0 (returnType _varType) Nothing)]
          case args' of
            [] -> do
              let path = MS.singleton $ BC.pack $ labelToString functionName
              pure . fmap (typeTuple,) . withCallInfo storageAddress codeAddress contract functionName hsh cc M.empty True False $ case returnType _varType of
                SVMType.Struct _ s -> (<|>) <$> handleStruct s path <*> handleSimple path
                SVMType.UnknownLabel s -> (<|>) <$> handleStruct s path <*> handleSimple path
                _ -> handleSimple path
            _ -> do
              let path = MS.snocList (MS.singleton $ BC.pack $ labelToString functionName) args'
              pure . fmap (typeTuple,) . withCallInfo storageAddress codeAddress contract functionName hsh cc M.empty True False $ case returnType _varType of
                SVMType.Struct _ s -> (<|>) <$> handleStruct s path <*> handleSimple path
                SVMType.UnknownLabel s -> (<|>) <$> handleStruct s path <*> handleSimple path
                _ -> handleSimple path
        _ -> case lookupFunction "fallback" of
          Just fallbackFunc -> do
            resolvedValList <- resolveArgs shouldPushSender fallbackFunc valList
            pure . bool id (pushSender from) shouldPushSender $
              runTheCall storageAddress codeAddress contract functionName hsh cc fallbackFunc resolvedValList currentReadOnly False
          _ -> throw (UnknownFunction "logFunctionCall" (labelToString functionName)) -- ^. CC.contractName)

  when (fnCalltype == CC.DelegateCall) $
    addDelegatecall storageAddress hsh (labelToText $ contract ^. CC.contractName)
  logFunctionCall valList storageAddress contract functionName f
  where
    convertValueToStoragePathPiece :: Value -> Maybe MS.StoragePathPiece
    convertValueToStoragePathPiece v =
      case v of
        SIntegral i -> Just $ MS.Index $ BC.pack $ show i
        SString s -> Just $ MS.Index $ DT.encodeUtf8 $ T.pack s
        SAddress a _ -> Just $ MS.Index $ BC.pack $ show a
        SBool b -> Just $ MS.Index $ bool "false" "true" b
        _ -> Nothing

logFunctionCall :: ValList -> Address -> CC.Contract -> SolidString -> SM (Maybe Value) -> SM (Maybe Value)
logFunctionCall args address contract functionName f = do
  onTracedSM contract $ do
    argStrings <- fmap (intercalate ", ") $ forM args showSM

    let shownFunc = labelToString functionName ++ "(" ++ argStrings ++ ")"
    multilineLog "Calling function" $
      boringBox
        [ "Address: " ++ format address,
          labelToString (contract ^. CC.contractName) ++ "/" ++ shownFunc
        ]

  result <- f

  onTracedSM contract $ do
    resultString <- maybe (return "()") showSM result
    liftIO $ putStrLn $ box ["returning from " ++ labelToString functionName ++ ":", resultString]

  return result

constructorFrame :: SM CC.Contract -> N.Sig args r -> N.Fn args r -> N.Fn args r
constructorFrame scope sig fun = go sig fun []
  where
    go :: N.Sig as result -> N.Fn as result -> [N.Dyn] -> N.Fn as result
    go (N.SigCons ty rest) action args = \value -> go rest (action value) (N.Dyn ty value : args)
    go signature@(N.SigNil _) action args = do
      contract <- scope
      info <- getCurrentCallInfo
      from <- Env.sender <$> getEnv
      values <- traverse toValue (reverse args)
      withConstructorFrame from (currentAddress info) (collectionHash info) (codeCollection info) contract values $ \arguments ->
        Runtime.withCallArguments "constructor" arguments (N.typedReturns signature action)

withConstructorFrame :: Address -> Address -> Keccak256 -> CC.CodeCollection -> CC.Contract -> ValList -> (ValList -> SM a) -> SM a
withConstructorFrame from to hsh cc contract' argVals' run = do
  let contractName' = contract' ^. CC.contractName
      argPairs = fromMaybe [] . fmap CC._funcArgs $ contract' ^. CC.constructor
      argTypeNames =
        map fst $
          sortOn snd $
            [ ((t, fromMaybe "" n), i)
              | (n, CC.IndexedType {CC.indexedTypeType = t, CC.indexedTypeIndex = i}) <- argPairs
            ]
  onTraced $
    liftIO $
      putStrLn $
        box
          ["running constructor: " ++ labelToString contractName' ++ "(" ++ intercalate ", " (map (labelToString . snd) argTypeNames) ++ ")"]

  argVals <- case contract' ^. CC.constructor of
    Nothing -> pure argVals'
    Just theConstructor -> validateFunctionArguments cc contract' "<constructor>" [] theConstructor argVals' >>= \case
      Just (_, vals) -> pure vals
      Nothing -> throw (InvalidArguments "constructor arguments don't match" (format (contractName', map renderValueShallow argVals')))

  Metered.functionEntry (ValueArguments argVals)

  withCallInfo to to contract' "constructor" hsh cc M.empty False False . pushSender from $ do
    result <- run $ maybe [] (const argVals) (contract' ^. CC.constructor)
    addDelegatecall to hsh $ labelToText contractName'
    pure result

initializeDefaults :: SM ()
initializeDefaults = do
  info <- getCurrentCallInfo
  let cc = codeCollection info
      contract' = currentContract info
      to = currentAddress info
  forM_ [(n, theType) | (n, CC.VariableDecl theType _ Nothing _ _) <- M.toList $ contract' ^. CC.storageDefs] $ \(n, theType) -> do
    case theType of
      SVMType.Mapping _ _ _ _ _ -> return ()
      SVMType.Array _ _ -> return ()
      t -> do
        defVal <- createDefaultValue cc contract' t
        currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
        for_ (toBasic currentBlockNum defVal) $ markDiffForAction to (MS.StoragePath [MS.Field $ BC.pack $ labelToString n])
  -- SVMType.Bool -> markDiffForAction to (MS.StoragePath [MS.Field $ BC.pack $ labelToString n]) $ MS.BBool False

getPrevBlockFacts :: MonadSM m => m ProposalFacts
getPrevBlockFacts = do
  env' <- getEnv
  case Env.prevBlock env' of
    Just facts -> pure facts
    Nothing ->
      maybe noProposalFacts bSumProposalFacts
        <$> A.lookup (A.Proxy @BlockSummary) (BlockHeader.parentHash $ Env.blockHeader env')

argsToVals :: CC.ArgList -> SM ValList
argsToVals = traverse literalValue
  where
    literalValue expression = do
      decrementGas 1
      case expression of
        CC.NumberLiteral _ n unit -> pure $ SInteger $ n * case unit of
          Nothing -> 1
          Just CC.Wei -> 1
          Just CC.Szabo -> 10 ^ (12 :: Integer)
          Just CC.Finney -> 10 ^ (15 :: Integer)
          Just CC.Ether -> 10 ^ (18 :: Integer)
        CC.DecimalLiteral _ n -> pure $ SDecimal (CC.unwrapDecimal n)
        CC.StringLiteral _ s -> pure $ SString s
        CC.AddressLiteral _ a -> pure $ SAddress a False
        CC.BoolLiteral _ b -> pure $ SBool b
        CC.HexaLiteral _ s -> pure $ SBytes $ either ((throw . ParseError "hexadecimal argument")) id (B16.decode (DT.encodeUtf8 s))
        CC.ArrayExpression _ xs -> SArray undeterminedType . V.fromList . map Constant <$> traverse literalValue xs
        CC.ObjectLiteral _ fields -> SStruct "" . M.map Constant <$> traverse literalValue fields
        _ -> throw (InvalidArguments "transaction argument must be a literal" (unparseExpression expression))

data CallValidation = NeedsValidation [SVMType.ArgumentOrigin] | AlreadyValidated | LegacyDirect [SVMType.ArgumentOrigin]

validatedCallMode :: CC.Func -> ValList -> CallValidation
validatedCallMode original vals
  | null (CC._funcOverload original) && not (any isReference vals) = AlreadyValidated
  | otherwise = NeedsValidation []
  where
    isReference SReference{} = True
    isReference _ = False

runTheCall :: Address -> Address -> CC.Contract -> SolidString -> Keccak256 -> CC.CodeCollection -> CC.Func -> ValList -> Bool -> Bool -> SM ([(Maybe SolidString, CC.IndexedType)], Maybe Value)
runTheCall = runTheCallValidated (NeedsValidation [])

runTheCallValidated :: CallValidation -> Address -> Address -> CC.Contract -> SolidString -> Keccak256 -> CC.CodeCollection -> CC.Func -> ValList -> Bool -> Bool -> SM ([(Maybe SolidString, CC.IndexedType)], Maybe Value)
runTheCallValidated validation address codeAddress contract name hsh cc original args ro ff = do
  Metered.functionEntry (ValueArguments args)
  (values, missing) <- case validation of
    AlreadyValidated -> pure (args, [])
    NeedsValidation origins -> validate origins
    LegacyDirect origins -> validate origins
  fun <- Runtime.compiledFunction codeAddress hsh cc contract name original
  result <- withCallInfo address codeAddress contract name hsh cc M.empty ro ff $
    Runtime.runAction cc contract name fun values missing
  pure (original ^. CC.funcVals, result)
  where
    validate origins = validateFunctionArguments cc contract name origins original args >>= \case
      -- A pre-fork direct call validated against any overload, but bound
      -- the resulting values positionally to the first declaration.
      Just (matched, vals)
        | LegacyDirect _ <- validation, length (CC._funcArgs matched) /= length (CC._funcArgs original) ->
            bindLegacyOverload cc contract original vals
        | otherwise -> pure (vals, [])
      Nothing ->
        let mismatchInfo = formatArgMismatch $ zip args (map (CC.indexedTypeType . snd) (CC._funcArgs original))
        in throw (TypeError ("argument type mismatch in '" ++ labelToString name ++ "'") mismatchInfo)

createCode :: Maybe Value -> T.Text -> T.Text -> ValList -> SM Address
createCode salt name source args = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "contract creation during read-only access" (T.unpack name))
  let name' = T.unpack name
      source' = T.unpack source
  ContractBuiltins.chargeCreation source'
  ContractBuiltins.checkCreation salt name' source' args
  creator <- getCurrentAddress
  (hsh, cc) <- compileForCreation source'
  address <- ContractBuiltins.creationAddress salt creator hsh name' args
  typedHashes <- parseTypedHashes <$> parseOptionsForCurrentBlock
  ContractBuiltins.createdAddress <$> create' typedHashes creator address hsh cc (stringToLabel name') args

-- | Compile the source of a contract being created. The native compiler
-- checks its types, so the type checker is not run here.
compileForCreation :: String -> SM (Keccak256, CC.CodeCollection)
compileForCreation source = do
  -- Because of the current testnet stateroot problem with contracts using an older version of
  -- create/create2 with incomplete codeptrs, this pragma will allow new contract using the
  -- create/create2 features to work correctly but unfortunately, even without the pragma, the contracts
  -- will still work but will have incorrect codeptrs.
  -- Thus, when the testnet wipes, this pragma can largely be removed because the old contracts on the
  -- testnet won't exist anymore and the stateroot mismatches will be fixed.
  isRunningTests <- Env.runningTests <$> getEnv
  opts <- parseOptionsForCurrentBlock
  pair@(hsh, cc) <- codeCollectionFromSourceWith opts isRunningTests False (DT.encodeUtf8 $ T.pack source)
  rejectCodelessImports opts (DT.encodeUtf8 $ T.pack source)
  addNewCodeCollection hsh cc
  pure pair

selfdestruct :: Address -> SM Bool
selfdestruct target = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "selfdestruct during read-only access" (format target))
  ContractBuiltins.selfdestruct target

derive :: Address -> T.Text -> T.Text -> ValList -> SM Address
derive address salt name args = do
  hsh <- getCodeHashForDerivation address
  getNewAddressWithSalt_unsafe address (T.unpack salt) (keccak256ToByteString hsh) <$> rlpForkValues (SString (T.unpack name) : args)
