{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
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

module Blockchain.SolidVM
  ( SolidVMBase,
    call,
    create,
    callReturnEnv,
    createReturnEnv,
  )
where

import BlockApps.Logging
import Blockchain.DB.CodeDB
import Blockchain.DB.ModifyStateDB (pay)
import Blockchain.Data.AddressStateDB
import Blockchain.Data.BlockHeader (BlockHeader)
import qualified Blockchain.Data.BlockHeader as BlockHeader
import Blockchain.Data.VmTrace
import Blockchain.Data.ExecResults
import qualified Control.Monad.Composable.StateDB as MP
import Blockchain.Forks (isArgumentTypeForkActive, isEmitArgForkActive, isOverloadDispatchForkActive)
import Blockchain.SolidVM.Builtins.ABI.Values.Metered (abiDecode)
import qualified Blockchain.SolidVM.Builtins as Builtins
import qualified Blockchain.SolidVM.Builtins.Casts as Casts
import qualified Blockchain.SolidVM.Builtins.Crypto.Metered as CryptoBuiltin
import qualified Blockchain.SolidVM.Builtins.Events.Metered as MeteredEvents
import qualified Blockchain.SolidVM.Builtins.Functions.Metered as Builtin
import qualified Blockchain.SolidVM.Builtins.Operators.Metered as Operators
import Blockchain.SolidVM.CodeCollectionDB
import qualified Blockchain.SolidVM.Environment as Env
import Blockchain.SolidVM.Exception
import Blockchain.SolidVM.GasInfo
import Blockchain.SolidVM.Metrics
import qualified Blockchain.SolidVM.Builtins.Operations.Metered as Metered
import Blockchain.SolidVM.Builtins.Size.Values (ValueArguments (..), chargeInnerAggregates, chargeNested, valueSize)
import Blockchain.SolidVM.Builtins.Size (GasSize)
import qualified Blockchain.SolidVM.Builtins.Casts.Metered as MeteredCasts
import qualified Blockchain.SolidVM.Builtins.Hashing as PureHashing
import qualified Blockchain.SolidVM.Builtins.Signatures as PureSignatures
import Blockchain.SolidVM.SM
import Blockchain.SolidVM.SetGet
import Blockchain.SolidVM.TraceTools
import SolidVM.Solidity.StaticAnalysis.Typechecker (showType, expressionType, isIntegerLiteral)
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Code
import SolidVM.Model.Delta
import SolidVM.Model.Event
import Blockchain.Strato.Model.Gas
import Blockchain.Strato.Model.Keccak256
import Blockchain.Stream.Action (Action)
import Blockchain.VMContext
import Blockchain.EthConf (ethConf)
import Blockchain.EthConf.Model (networkConfig)
import qualified Blockchain.EthConf.Model as Conf
import Control.Applicative
import Control.DeepSeq (force)
import Control.Exception (throw)
import Control.Lens hiding (Context, assign, from, to, uncons, unsnoc)
import Control.Monad
import qualified Control.Monad.Change.Alter as A
import qualified Control.Monad.Change.Modify as Mod
import Control.Monad.IO.Class
import Data.Bits
import Data.Bool (bool)
import qualified Data.ByteString        as B
import qualified Data.ByteString.Base16 as B16
import qualified Data.ByteString.Char8 as BC
import Data.Decimal
import Data.Char (isDigit)
import Data.Foldable (for_)
import Data.List
import qualified Data.List.NonEmpty as NE
import qualified Data.Map as M
import Data.Maybe
import qualified Data.Sequence as Q
import qualified Data.Set as S
import Data.Source
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as DT
import Data.Time.Clock.POSIX
import Data.Traversable
import qualified Data.Vector as V
import Debugger
import GHC.Exts hiding (breakpoint)
--import Blockchain.DB.RawStorageDB
import Blockchain.Data.BlockSummary (BlockSummary (..))
import Blockchain.Data.ProposalFacts
--import Blockchain.DB.MemAddressStateDB

import Network.Haskoin.Crypto.BigWord ()
import qualified SolidVM.Model.CodeCollection as CC
import SolidVM.Model.SolidString
import qualified SolidVM.Model.Storable as MS
import qualified SolidVM.Model.Type as SVMType
import SolidVM.Model.Value
import SolidVM.Solidity.Parse.ParserTypes
import qualified SolidVM.Solidity.Parse.Fast.Parser as Fast
import qualified SolidVM.Solidity.Parse.Fast.Types as Types
import SolidVM.Solidity.Parse.UnParser hiding (sortWith)
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafePerformIO)
import qualified Text.Colors as C
import Text.Format
import Text.Printf
import Text.Read (readMaybe)
import Text.Tools
import UnliftIO hiding (assert)


-- | The evaluator runs in the node monad and nowhere else.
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
onTracedSM :: MonadSM m => CC.Contract -> m () -> m ()
onTracedSM _ = when (Conf.svmTrace (Conf.debugConfig ethConf))

withSrcPos :: MonadIO m => SourceAnnotation () -> String -> m ()
withSrcPos pos str =
  liftIO . putStrLn $
    concat
      [ show $ _sourceAnnotationStart pos,
        ": ",
        str
      ]

runExpr :: MonadSM m => EvaluationRequest -> m EvaluationResponse
runExpr exprText = withoutDebugging . withStaticCallInfo $ do
  -- TODO: allow write access once we figure out how to discard changes
  let eExpr = Fast.parseExpression initialParserState "" exprText
  case eExpr of
    Left pe -> pure . Left . T.pack $ show pe
    Right expr -> do
      eRes <- attempt $ do
        var <- expToVar expr
        val <- getVar var
        str <- showSM val
        case (force str) of -- stupid code to get lazy exceptions to be thrown within the try block
          [] -> pure []
          xs -> pure xs
      case eRes of
        Left e@InternalError{} -> throwIO e
        _ -> pure $ bimap (T.pack . displayException) T.pack eRes

solidVMBreakpoint :: MonadSM m => SourceAnnotation () -> m ()
solidVMBreakpoint ann = do
  -- Catch-up / production: no debugger, no tracer. The old path updated
  -- source pos, walked the call stack, and probed breakpoints on every
  -- statement. None of that is in the state root.
  dbgHot <- debugIsHot
  when dbgHot $ solidVMBreakpointHot ann
{-# INLINE solidVMBreakpoint #-}

solidVMBreakpointHot :: MonadSM m => SourceAnnotation () -> m ()
solidVMBreakpointHot ann = do
  let pos = _sourceAnnotationStart ann
  Mod.modify_ (Mod.Proxy @[CallInfo]) $ \case
    [] -> pure []
    (ci : cis) -> pure $ ci {currentSourcePos = Just pos} : cis
  mTracer <- Mod.get (Mod.Proxy @(Maybe VmTracer))
  for_ mTracer $ \_ -> do
    depth <- length <$> Mod.get (Mod.Proxy @[CallInfo])
    GasInfo {_gasLeft = Gas gl} <- Mod.get (Mod.Proxy @GasInfo)
    traceStatement mTracer (T.pack $ _sourcePositionName pos) (_sourcePositionLine pos) (_sourcePositionColumn pos) depth gl
  breakpoint runExpr

-- end debugger-related code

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
    (hsh, cc) <- codeCollectionFromSourceWith opts isRunningTests True $ DT.encodeUtf8 initCode
    rejectCodelessImports opts $ DT.encodeUtf8 initCode
    addNewCodeCollection hsh cc
    let eArgExps = traverse (Fast.parseArg initialParserState "") argsStrings
        !argExps = either ((throw . ParseError "create arguments") . show) id eArgExps
    argVals <- argsToVals argExps

    create' (parseTypedHashes opts) sender' newAddress hsh cc (textToLabel contractName) argVals

create' :: MonadSM m => Bool -> Address -> Address -> Keccak256 -> CC.CodeCollection -> SolidString -> ValList -> m ExecResults
create' typedHashes creator newAddress ch cc contractName' valList = do
 assertNotConstructing newAddress
 withContractConstruction newAddress $ \deferPublication -> do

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
  runTheConstructors creator newAddress ch cc contractName' resolvedValList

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

-- | Helium transactions sealed as failed by the old parser's rejection of hex"" (see 'callReturnEnv').
heliumLegacyArgFailures :: [(Integer, Keccak256)]
heliumLegacyArgFailures =
    [ (573497, keccak256FromHex "0ca46ee0eaee987ad33e49f15c57e2c2d16c1efa26d5629b5d97a76e0efdda61")
    , (573498, keccak256FromHex "d22543e2cf262434b5f03120454a7e3b958b175618c54b92e041b3e392a39a64")
    , (573511, keccak256FromHex "ca5498b51a3a92400f5187a1352b0be128c42dfd2de2a32e470cfe27efce3666")
    , (573512, keccak256FromHex "435ae29c6defec0011db4c645e764375f493c41e7255f413538fd61cb6427578")
    , (573526, keccak256FromHex "c5d24c8a28c0bf693d17a391e98525e153360b24e9b7f2d8923c617706f23015")
    , (573527, keccak256FromHex "79594488e567d1d18f3b3e5a490659331617c42903c009c8c99f7108b8e867f0")
    , (573531, keccak256FromHex "1754c60122996a6e824449a041e1637bc8dfc245550fc591a25e2f72cd598a4b")
    , (573532, keccak256FromHex "540b0ddd9d8637ef5baab2954aaa14a1dab73b30b74a4312efc2fd213f204c16")
    , (573543, keccak256FromHex "c07fdec6ce3112c043281a0fdbc6e32c4399e901e382e4364e20da7f1782de65")
    , (573544, keccak256FromHex "02f0ed301bc40e4a3bed332a10bd70dbda3db7cf5f0cc9b97bdb2f7015b40a86")
    ]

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
        -- Helium network ID = 114784819836269
        -- These helium blocks hold settleDeposit calls whose last argument is hex"", which the
        -- parser of the time rejected, so the chain has them sealed as failed transactions.
        -- The parser now accepts hex""; fail exactly those transactions the old way to
        -- compensate for the old bug already hardcoded in the chain.
        isHeliumLegacyArgFailure =
          Conf.networkID (networkConfig ethConf) == 114784819836269
            && (BlockHeader.number blockData, txHash') `elem` heliumLegacyArgFailures
        !argExps
          | null argsStrings = []
          | isHeliumLegacyArgFailure = throw (ParseError "call arguments" ("hex\"\" rejected by the parser that sealed this block" :: String))
          | otherwise =
              either ((throw . ParseError "call arguments") . show) id $
                traverse (Fast.parseArg (initialParserStateWithLength srcLength) "") argsStrings
    argVals <- argsToVals argExps

    maybeVal <-
      call' sender' codeAddress (fromMaybe CC.DefaultCall mFuncCallType) (textToLabel funcName) argExps argVals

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
  MonadSM m =>
  Address ->
  Address ->
  CC.FunctionCallType ->
  SolidString ->
  CC.ArgList ->
  ValList ->
  m (Maybe Value)
call' from to' fnCalltype functionName argExps valList = do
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
  -- Consensus-visible: see 'isOverloadDispatchForkActive'.
  overloadDispatch <- isOverloadDispatchForkActive . BlockHeader.number . Env.blockHeader <$> getEnv
  (contract, hsh, cc) <- getCodeAndCollection codeAddress

  unless (maybe False ((storageAddress ==) . currentAddress) currentCall) $
    initializeAction storageAddress

  let lookupFunction name = M.lookup name (contract ^. CC.functions)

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
        -- Each part of a returned tuple is copied from the contract that returned it.
        Just (STuple returned) | isExternal -> storageCopyForkActive >>= \case
          False -> pure v
          True -> do
            let types = [t | (_, CC.IndexedType _ t _) <- ts] ++ repeat (SVMType.UnknownLabel "")
            resolved <- for (zip types $ V.toList returned) $ \(t, var) ->
              Constant <$> (resolveArgRef storageAddress contract cc t =<< weakGetVar var)
            pure . Just . STuple $ V.fromList resolved
        -- Nor does a place inside a returned array or struct leave its contract.
        Just returned | isExternal -> do
          let retType = case ts of
                [(_, CC.IndexedType _ t _)] -> t
                _ -> SVMType.UnknownLabel ""
          Just <$> resolveArgRef storageAddress contract cc retType returned
        _ -> pure v

      resolveArgs shouldResolve theFunction args
        | shouldResolve = resolveArgRefs from contract cc (CC._funcArgs theFunction) args
        | otherwise     = pure args

      -- The functions of a name that this caller may run: from another
      -- contract, the public and external ones. The first stands for the
      -- name and carries the rest as its overloads.
      -- Before the fork only the first one's visibility counts, and it keeps
      -- every overload.
      callable candidate = not isExternal || candidate ^. CC.funcVisibility `notElem` [Just CC.Private, Just CC.Internal]
      reachable declared = case filter callable (declared : CC._funcOverload declared) of
        first : others | overloadDispatch -> pure first {CC._funcOverload = others}
        _ | not overloadDispatch && callable declared -> pure declared
        _ -> throw (UnknownFunction "logFunctionCall" (labelToString functionName))

      -- A delegatecall shares the caller's storage, so array, struct and
      -- mapping references stay live. A value-typed reference is read now.
      resolveDelegateArgs theFunction args = argReferenceForkActive >>= \case
        False -> pure args
        True -> do
          let staysLive t = isReferenceType cc contract t || t == SVMType.Variadic
              go ((_, CC.IndexedType _ t _) : ts') (v@(SReference _) : vs')
                | not (staysLive t) = (:) <$> resolveArgRef from contract cc t v <*> go ts' vs'
              go (_ : ts') (v : vs') = (v :) <$> go ts' vs'
              go _ vs' = pure vs'
          go (CC._funcArgs theFunction) args

  let isConstructorName n = T.strip (T.takeWhile (/= '(') (labelToText n)) == "<constructor>"
  when (any isConstructorName [functionName, functionName']) $
    throw (UnknownFunction "constructor cannot be called on a deployed contract" (format (functionName, map renderValueShallow valList)))

  f <- (nullifyRefs =<<) <$> case (lookupFunction functionName', fnCalltype) of
      -- Standard contract call
      -- (Just theFunction, _)
      (Just declared, CC.DefaultCall) -> do
        theFunction <- reachable declared
        resolvedValList <- resolveArgs shouldPushSender theFunction valList
        -- An overloaded name runs the function that matches the arguments.
        (matched, vals, validation) <-
          if not overloadDispatch || null (CC._funcOverload theFunction)
            then pure (theFunction, resolvedValList, NeedsValidation argExps)
            else validateFunctionArguments cc contract functionName' argExps theFunction resolvedValList >>= \case
              Just (overload, vals') -> pure (overload, vals', validatedCallMode overload vals')
              Nothing -> pure (theFunction, resolvedValList, NeedsValidation argExps)
        pure . bool id (pushSender from) shouldPushSender $
          runTheCallValidated validation storageAddress codeAddress contract functionName' hsh cc matched vals currentReadOnly False
      -- Handles .call() and .delegatecall() logic
      (Just declared, _) -> do
        theFunction <- reachable declared
        validateFunctionArguments cc contract functionName' argExps theFunction valList >>= \case
          Just (theFunction', valList') -> do
            resolvedValList <-
              if fnCalltype == CC.DelegateCall
                then resolveDelegateArgs theFunction' valList'
                else resolveArgs shouldPushSender theFunction' valList'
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
          let checkIndices typ (v : vs) = case typ of
                SVMType.Mapping _ keyType valueType _ _ -> do
                  void $ coerceUnsignedValue contract cc keyType v
                  checkIndices valueType vs
                SVMType.Array valueType _ -> do
                  void $ coerceUnsignedValue contract cc (SVMType.Int (Just False) Nothing) v
                  checkIndices valueType vs
                _ -> pure ()
              checkIndices _ [] = pure ()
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
              handleStruct s path = do
                mFields <- case M.lookup s $ contract ^. CC.structs of
                  Just vals -> pure . Just $ (\(a, t, _) -> (a, CC.fieldTypeType t)) <$> vals
                  Nothing -> do
                    let !vals' = M.lookup s $ cc ^. CC.flStructs
                    pure $ map (\(a, t, _) -> (a, CC.fieldTypeType t)) <$> vals'
                for mFields $ \fields -> do
                  let fieldsToLoad = catMaybes $ (\(n, t) -> case t of
                          SVMType.Error{} -> Nothing
                          SVMType.Array{} -> Nothing
                          SVMType.Mapping{} -> Nothing
                          _ -> Just n
                        ) <$> fields
                  fieldVals <- for fieldsToLoad $ \fieldName ->
                    getVar $ Constant $ SReference $ path `MS.snoc` MS.Field (BC.pack $ labelToString fieldName)
                  fieldVars <- traverse createVar fieldVals
                  pure . STuple $ V.fromList fieldVars
              handleSimple path = do
                v <- getVar $ Constant $ SReference path
                pure $ Just v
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

logFunctionCall :: MonadSM m => ValList -> Address -> CC.Contract -> SolidString -> m (Maybe Value) -> m (Maybe Value)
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

argsToVals :: MonadSM m => CC.ArgList -> m ValList
argsToVals args = do
    vals <- traverse (getVar <=< expToVar) args
    pure $ case reverse vals of
      SVariadic vs : rest -> reverse rest ++ vs
      _ -> vals

-- | Get values from pre-computed Variables (avoids re-evaluating expressions)
argsToValsFromVars :: MonadSM m => [Variable] -> m ValList
argsToValsFromVars vars = do
    vals <- traverse getVar vars
    pure $ case reverse vals of
      SVariadic vs : rest -> reverse rest ++ vs
      _ -> vals


-- | Zip struct field definitions with argument values, collecting trailing
-- args into an SVariadic when the last field has Variadic type.
zipStructFields :: [(SolidString, CC.FieldType, a)] -> [Value] -> [(SolidString, Value)]
zipStructFields [] _ = []
zipStructFields [(name, ft, _)] args
  | CC.fieldTypeType ft == SVMType.Variadic = [(name, SVariadic args)]
zipStructFields ((name, _, _) : rest) (v : vs) = (name, v) : zipStructFields rest vs
zipStructFields _ [] = []

-- | Run a function's modifiers around its body. Each modifier runs in a scope
-- of its own that holds its parameters; the body and the later modifiers run
-- in the function's scope and see none of them.
runModifiersAndStatements :: MonadSM m => [([((SolidString, SVMType.Type), Value)], [CC.Statement])] -> m (Maybe Value) -> m (Maybe Value)
runModifiersAndStatements mods body = do
  functionScope <- NE.head . localVariables <$> getCurrentCallInfo
  let run [] = body
      run ((params, ss) : rest) = withLocalVars $ do
        for_ params $ \((n, typ), v) -> addTypedLocalVariable typ n v
        let go statements = do
              (mv, statements') <- runStatements statements
              case mv of
                Just SContinue -> do
                  mv1 <- withLocalVars $ setLocalScope functionScope >> run rest
                  mv2 <- go statements'
                  pure $ mv2 <|> mv1
                _ -> pure mv
        go ss
  run mods

runStatementBlock :: MonadSM m => [CC.Statement] -> m (Maybe Value)
runStatementBlock = fmap fst . runStatementBlock'

-- Avoid allocating a local-variable scope for blocks that cannot bind locals.
-- Keep the conservative cases scoped: declarations, for-loop declarations,
-- and both try/catch forms (whose result/catch binders are added dynamically).
blockNeedsLocalScope :: [CC.Statement] -> Bool
blockNeedsLocalScope = any statementNeedsLocalScope
  where
    statementNeedsLocalScope (CC.SimpleStatement (CC.VariableDefinition _ _) _) = True
    statementNeedsLocalScope (CC.ForStatement (Just (CC.VariableDefinition _ _)) _ _ _ _) = True
    statementNeedsLocalScope (CC.SolidityTryCatchStatement _ _ _ _ _) = True
    statementNeedsLocalScope (CC.TryCatchStatement _ _ _) = True
    statementNeedsLocalScope _ = False

runStatementBlock' :: MonadSM m => [CC.Statement] -> m (Maybe Value, [CC.Statement])
runStatementBlock' stmts
  | blockNeedsLocalScope stmts = withLocalVars $ runStatements stmts
  | otherwise = runStatements stmts

runStatements :: MonadSM m => [CC.Statement] -> m (Maybe Value, [CC.Statement])
runStatements [] = return (Nothing, [])
runStatements (s : rest) = do
  onTraced $ do
    when False printFullStackTrace -- Too verbose, only turn on by hand when needed
    funcName <- getCurrentFunctionName
    liftIO $ putStrLn $ C.green $ labelToString funcName ++ "> " ++ unparseStatement s

  ret <- runStatement s

  case ret of
    Nothing -> runStatements rest
    v -> return (v, rest)

runStatement :: MonadSM m => CC.Statement -> m (Maybe Value)
runStatement (CC.RevertStatement mString theArgs pos) = do
  -- Below defined logic works well for REVERT statement use-cases:
  --    revert();

  --    revert(args);
  --    revert("error message")

  --    revert customError(args);
  --    revert customError("error message")
  solidVMBreakpoint pos
  g <- getCurrentContract
  currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
  case mString of
    Just name -> do
      err <- case M.lookup name $ CC._errors g of
        Just _ -> do
          argVals <- mapM (getVar <=< expToVar) theArgs
          let listOfVals = mapMaybe (\x -> toBasic currentBlockNum x) argVals

          return $ throw (CustomError "Reverting based on  Error Method:" (labelToString name) listOfVals)
        Nothing -> do throw (RevertError "REVERT: to initial state" (labelToString name))
      pure $ err
    Nothing -> do
      argVals <- mapM (getVar <=< expToVar) theArgs
      let listOfVals = mapMaybe (\x -> toBasic currentBlockNum x) argVals
      return $ throw $ RevertError "REVERT" (intercalate ", " (map (T.unpack . MS.formatBasicValueForSQL) listOfVals))

-- Assignment to an index into an array or mapping
runStatement st@(CC.SimpleStatement (CC.ExpressionStatement ep@(CC.Binary _ "=" dst@(CC.IndexAccess _ parent (Just indExp)) src)) pos) = do
  solidVMBreakpoint pos
  srcVar <- expToVar src
  srcVal <- getVar srcVar

  cntrct <- getCurrentContract
  onTracedSM cntrct $ do
    valString <- showSM srcVal
    withSrcPos pos $ "    Setting: " ++ unparseExpression dst ++ " = " ++ valString

  pVar <- expToVar parent
  pVal <- weakGetVar pVar

  case pVal of
    SArray elementT fs -> do
      indVal <- getVar =<< expToVar indExp
      case indVal of
        SIntegral ind -> do
          when ((ind >= toInteger (V.length fs) || 0 > ind)) (throw (InvalidWrite "Cannot assign a value outside the allocated space for an array" (unparseStatement st)))
          setArrayElement pVar elementT fs (fromIntegral ind) srcVal
          return Nothing
        _ -> throw (TypeError ("array index value (" ++ (T.unpack (renderValueShallow indVal)) ++ ") is not an integer") (unparseStatement st))
    SMap keyT valueT theMap -> do
      theIndex <- getVar =<< expToVar indExp
      case pVar of
        TypedVariable (SVMType.Mapping _ keyType _ _ _) _ -> void $ enforceUnsignedType keyType theIndex
        _ -> pure ()
      cell <- liftIO $ Variable valueT <$> newIORef srcVal
      let newMap = M.insert theIndex cell theMap
      setVar pVar (SMap keyT valueT newMap)
      return Nothing
    SBytes bs -> do
      indVal <- getVar =<< expToVar indExp
      case (indVal, srcVal) of
        (SIntegral ind, SIntegral val) -> do
          let ind' = fromIntegral ind
          when ((ind' >= B.length bs || 0 > ind')) (throw (InvalidWrite "Cannot assign a value outside the allocated space for a bytestring" (unparseExpression ep)))
          let (pre', post) = B.splitAt ind' bs
              newVal = SBytes $ B.concat
                [ pre'
                , B.singleton . fromIntegral $ val .&. 0xff
                , maybe "" snd $ B.uncons post
                ]
          setVar pVar newVal
          pure Nothing
        (_, SIntegral _) -> throw (TypeError ("bytestring index value (" ++ (T.unpack (renderValueShallow indVal)) ++ ") is not an integer") (unparseExpression ep))
        _ -> throw (TypeError ("bytestring element cannot be set to a non-integer (" ++ (T.unpack (renderValueShallow srcVal)) ++ ")") (unparseExpression ep))
    _ -> do
      -- If it's a mapping, (expToVar dst) IS a reference, so we can set directly to it
      dstVar <- expToVar dst
      setVar dstVar srcVal
      return Nothing
runStatement st@(CC.SimpleStatement (CC.ExpressionStatement (CC.Binary _ "=" (CC.IndexAccess _ _ Nothing) _)) pos) = do
  solidVMBreakpoint pos
  throw (MissingField "index value cannot be empty" (unparseStatement st))
runStatement (CC.SimpleStatement (CC.ExpressionStatement (CC.Binary _ "=" dst src)) pos) = do
  solidVMBreakpoint pos
  dstVar <- expToVar dst
  srcVal <- getVar =<< expToVar src

  setVar dstVar srcVal

  cntrct <- getCurrentContract
  onTracedSM cntrct $ do
    valString <- showSM srcVal
    withSrcPos pos $ "    Setting: " ++ unparseExpression dst ++ " = " ++ valString

  return Nothing

runStatement (CC.SimpleStatement (CC.ExpressionStatement e) pos) = do
  solidVMBreakpoint pos
  _ <- getVar =<< expToVar e
  return Nothing -- just throw away the return value
runStatement s@(CC.SimpleStatement (CC.VariableDefinition entries maybeExpression) pos) = do
  solidVMBreakpoint pos
  let !maybeLoc = case entries of
        [e] -> CC.vardefLocation e
        es ->
          if any ((== Just CC.Storage) . CC.vardefLocation) es
            then -- It is possible to supply locations in tuple definitions, but
            -- I'm not sure what that exactly looks like when its not memory.
              throw (UnsupportedFeature "storage-qualified tuple declaration" (unparseStatement s))
            else Nothing
  let singleType = case entries of
        [e] -> fromMaybe (throw (TypeError "inferred variable declaration requires an initializer" (unparseStatement s))) $ CC.vardefType e
        _ -> throw (TypeError "tuple declaration requires an initializer" (unparseStatement s))
  (_, cc) <- getCurrentCodeCollection
  !value <-
    case maybeExpression of
      Nothing -> do
        ctract <- getCurrentContract
        forked <- storageCopyForkActive
        -- A storage variable declared without a value names no place yet.
        if forked && maybeLoc == Just CC.Storage
          then pure SUnboundStorage
          else createDefaultValueWith (decrementGas 1) cc ctract singleType
      Just e -> do
        source <- expToVar e
        rhs <- weakGetVar source
        contract <- getCurrentContract
        forked <- storageCopyForkActive
        case (maybeLoc, rhs) of
          (Just CC.Storage, SReference {}) | not forked -> return rhs
          (_, SReference {}) | not forked ->
            if referenceTypeBeforeCopyRules cc contract singleType && singleType /= SVMType.Variadic
              then getMemberBase (Constant rhs)
              else getVar (Constant rhs)
          -- A variable declared memory holds a copy of what is in storage.
          (Just CC.Memory, SReference {}) -> toMemory singleType rhs
          -- Any other variable of an array, struct or mapping type is another name for the place.
          (_, SReference {}) | isReferenceType cc contract singleType -> return rhs
          (_, SReference {}) -> getVar source
          (_, c) -> return c

  cntrct <- getCurrentContract
  onTracedSM cntrct $ do
    valueString <- showSM value
    let toName :: CC.VarDefEntry -> SolidString
        toName CC.BlankEntry = ""
        toName vde = CC.vardefName vde
    withSrcPos pos $
      printf "             creating and setting variables: (%s)\n" $
        intercalate ", " (map (labelToString . toName) entries)
    withSrcPos pos $ printf "             to: %s\n" valueString

  case (entries, value) of
    ([CC.VarDefEntry typ _ name _], _) -> maybe (addLocalVariable name value) (\t -> addTypedLocalVariable t name value) typ
    ([CC.BlankEntry], _) -> throw (ParseError "cannot declare single nameless variable" (unparseStatement s))
    (_, STuple variables) -> do
      checkArity "var declaration tuple" (V.length variables) (length entries)
      let nonBlanks = [(n, typ, loc, v) | (CC.VarDefEntry typ loc n _, v) <- zip entries $ V.toList variables]
      contract <- getCurrentContract
      --We get the values first so in the case of (x,y) = (y,x) we can still set the variables to the correct values
      nonBlanks' <- forM nonBlanks $ \(n, typ, loc, v) -> do
        v' <- weakGetVar v >>= \case
          -- As in a declaration of one variable: memory holds a copy, any other array or struct variable names the place.
          place@SReference {} | loc == Just CC.Memory, Just t <- typ -> toMemory t place
          place@SReference {} | Just t <- typ, isReferenceType cc contract t -> pure place
          SReference {} -> getVar v
          -- An array or struct already in memory is shared.
          held -> pure held
        return (n, typ, v')
      forM_ nonBlanks' $ \(name', typ, v) -> do
        logAssigningVariable v
        maybe (addLocalVariable name' v) (\t -> addTypedLocalVariable t name' v) typ
    _ -> throw (TypeError "VariableDefinition expected a tuple" $ T.unpack (renderValueShallow value))

  return Nothing
runStatement (CC.SolidityTryCatchStatement tryExpression returnsDecl statementsForSuccess catchBlockMap pos) = do
  solidVMBreakpoint pos
  -- currentCallInfo <- getCurrentCallInfo

  mRes <- attempt $ do
    expResultVal <- getVar =<< expToVar tryExpression
    return expResultVal
  case mRes of
    Left ex -> do
      res1 <- solidityExceptionHandler catchBlockMap ex
      return res1
    Right aRealVal -> do
      case returnsDecl of
        Nothing -> do
          sfsRes <- runStatementBlock statementsForSuccess
          return $ sfsRes
        Just xs -> do
          vecOfVars <- case aRealVal of
            STuple vec -> pure vec
            v -> pure . V.singleton $ Constant v
          let vars = V.toList vecOfVars
          if length vars /= length returnsDecl
            then throw (TypeError "try/catch statement expected a tuple of the same length as the returns statement" $ format (T.pack (unparseExpression tryExpression), renderValueShallow aRealVal))
            else do
              forM_ (zip vars xs) $ \(var, (name, typ)) -> do
                val <- getVar var
                addTypedLocalVariable typ name val
              sfsRes' <- runStatementBlock statementsForSuccess
              return sfsRes'
runStatement (CC.TryCatchStatement tryBlock catchBlockMap pos) = do
  solidVMBreakpoint pos
  mRes <- attempt $ do
    val <- runStatementBlock tryBlock
    pure $ val
  case mRes of
    Left ex -> do
      res1 <- solidVMExceptionHandler catchBlockMap ex
      return res1
    Right res -> return res
runStatement (CC.IfStatement condition code' maybeElseCode pos) = do
  solidVMBreakpoint pos
  conditionResult <- getBool =<< expToVar condition

  onTraced $ do
    if conditionResult
      then withSrcPos pos $ "       if condition succeeded, running internal code"
      else withSrcPos pos $ "       if condition failed, skipping internal code"

  if conditionResult
    then runStatementBlock code'
    else case maybeElseCode of
      Just elseCode -> runStatementBlock elseCode
      Nothing -> return Nothing
runStatement (CC.WhileStatement condition code pos) = do
  solidVMBreakpoint pos

  while (getBool =<< expToVar condition) $! do
    onTraced $ withSrcPos pos $ C.red "^^^^^^^^^^^^^^^^^^^^ loopy! "
    result <- runStatementBlock code
    return result

runStatement (CC.DoWhileStatement code condition pos) = do
  solidVMBreakpoint pos
  doWhile (getBool =<< expToVar condition) $! do
    onTraced $ withSrcPos pos $ C.red "^^^^^^^^^^^^^^^^^^^^ loopy! "
    result <- runStatementBlock code
    return result

--TODO- all the variables declared in an `if` or `for` code block need to be deleted when the block is finished....
runStatement (CC.ForStatement maybeInitStatement maybeConditionExp maybeLoopExp code pos) = do
  solidVMBreakpoint pos
  _ <-
    case maybeInitStatement of
      Just initStatement -> runStatement $ CC.SimpleStatement initStatement pos
      _ -> return Nothing

  let conditionExp =
        case maybeConditionExp of
          Just x -> x
          Nothing -> CC.BoolLiteral pos True

  let loopExp =
        case maybeLoopExp of
          Just x -> x
          Nothing -> (CC.NumberLiteral pos 1 Nothing)

  let condition = getBool =<< expToVar conditionExp

  while condition $! do
    onTraced $ withSrcPos pos $ C.red "^^^^^^^^^^^^^^^^^^^^ loopy! "
    result <- runStatementBlock code
    _ <- getVar =<< expToVar loopExp
    return result
runStatement (CC.Break pos) = do
  solidVMBreakpoint pos
  return $ Just SBreak
runStatement (CC.Continue pos) = do
  solidVMBreakpoint pos
  return $ Just SContinue
runStatement (CC.Return maybeExpression pos) = do
  solidVMBreakpoint pos

  case maybeExpression of
    Just e -> do
      var <- expToVar e
      var' <- getVar var
      onTraced $ liftIO $ putStrLn $ (C.green ">> Returned value: ") ++ show var'
      return $ Just var'
    Nothing -> return $ Just SNULL
runStatement (CC.Throw expr pos) = do
  solidVMBreakpoint pos
  (name, args) <- do
    case expr of
      CC.FunctionCall _ (CC.Variable _ n) a -> pure (n, a)
      _ -> throw (InvalidArguments "Invalid argument for throw." (unparseExpression expr))
  argVals <- mapM (getVar <=< expToVar) args
  currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
  let listOfVals = mapMaybe (\x -> toBasic currentBlockNum x) argVals
  throw (CustomError "Custom user error thrown" (labelToString name) listOfVals)
runStatement (CC.AssemblyStatement (CC.MloadAdd32 dst src) pos) = do
  solidVMBreakpoint pos
  srcVar <- expToVar (CC.Variable pos $ textToLabel src)
  dstVar <- expToVar (CC.Variable pos $ textToLabel dst)

  -- TODO(tim): should this hex encode src and pad?
  setVar dstVar =<< getVar srcVar
  return Nothing
runStatement st@(CC.EmitStatement eventName exptups pos) = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "Invalid event emission during read-only access" (labelToString eventName))
  -- emit MemberAdded(<address>, <enode>);
  solidVMBreakpoint pos
  exps <- mapM (expToVar . snd) exptups
  -- Consensus-visible through the receipts root: see 'isEmitArgForkActive'.
  -- Before it, args keep their storage references and unwritten values.
  emitArgFork <- isEmitArgForkActive . BlockHeader.number . Env.blockHeader <$> getEnv
  expVals <-
    if emitArgFork
      then mapM (forceValue <=< getVar) exps
      else mapM (forceLoadVar . Constant <=< getVar) exps

  curCnct <- getCurrentContract
  MeteredEvents.emit forceValue emitArgFork curCnct (unparseStatement st) eventName expVals
  return Nothing
runStatement (CC.UncheckedStatement code pos) = do
  solidVMBreakpoint pos
  runStatementBlock code

--runs the "_;" operator in a modifier statement
runStatement (CC.ModifierExecutor pos) = do
  solidVMBreakpoint pos
  return $ Just SContinue
runStatement x = throw (UnknownStatement "unknown statement in call to runStatement: " (show x))

-- | Write one element of a memory array. An element holds the value it is
-- given, in a cell of its own.
--
-- From 'memoryReferenceForkActive' the write goes into the element's cell and
-- the array is not rebuilt, so every name that refers to the array sees it. An
-- array that was built from plain values has no cells yet and is given them
-- here, once. Before it, the array is rebuilt around a new cell.
setArrayElement :: MonadSM m => Variable -> SVMType.Type -> V.Vector Variable -> Int -> Value -> m ()
setArrayElement array elementT cells slot value = memoryReferenceForkActive >>= \case
  False -> rebuild cells
  True -> case plainValue (cells V.! slot) of
    Nothing -> flip setVar value =<< arrayElement array elementT (cells V.! slot)
    Just _ -> rebuild =<< for cells (\cell -> maybe (pure cell) createVar (plainValue cell))
  where
    rebuild from = do
      checked <- enforceUnsignedType elementT value
      cell <- liftIO $ Variable elementT <$> newIORef checked
      setVar array . SArray elementT $ from V.// [(slot, cell)]
    plainValue (Constant plain) = Just plain
    plainValue (TypedVariable _ var) = plainValue var
    plainValue (Variable _ _) = Nothing

arrayElement :: MonadSM m => Variable -> SVMType.Type -> Variable -> m Variable
arrayElement array elementT cell
  | elementT == undeterminedType = typedElement array cell
  | otherwise = typedElement array cell >>= typedVariable elementT

while :: MonadSM m => m Bool -> m (Maybe Value) -> m (Maybe Value)
while condition code = do
  c <- condition
  onTraced $ liftIO $ putStrLn $ C.red $ "^^^^^^^^^^^^^^^^^^^^ loopy condition: " ++ show c
  decrementGas 1
  if c
    then do
      result <- code
      case result of
        Nothing -> while condition code
        Just SContinue -> while condition code
        Just SBreak -> return Nothing
        _ -> return result
    else return Nothing

doWhile :: MonadSM m => m Bool -> m (Maybe Value) -> m (Maybe Value)
doWhile condition code = do
  result <- code
  decrementGas 1
  case result of
    Nothing -> do
      c <- condition
      onTraced $ liftIO $ putStrLn $ C.red $ "^^^^^^^^^^^^^^^^^^^^ loopy condition: " ++ show c
      if c
        then doWhile condition code
        else return Nothing
    Just SBreak -> return Nothing
    Just SContinue -> doWhile condition code
    _ -> return result

expToPath :: MonadSM m => CC.Expression -> m MS.StoragePath
expToPath (CC.Variable _ x) = do
  callInfo <- getCurrentCallInfo
  let path = MS.singleton $ BC.pack $ labelToString x
  case x `M.lookup` NE.head (localVariables callInfo) of
    Just var -> do
      val <- weakGetVar var
      case val of
        SReference apt -> return apt
        _ -> throw (TypeError "expToPath should never be called for a local variable" ((format x) ++ " = " ++ T.unpack (renderValueShallow val)))
    Nothing -> return path
expToPath x@(CC.IndexAccess _ parent mIndex) = do
  parPath <- do
    parvar <- expToVar parent
    case parvar of
      Constant (SReference apt) -> return apt
      TypedVariable _ (Constant (SReference apt)) -> return apt
      _ -> expToPath parent

  idx <- getVar =<< maybe (throw (TypeError "empty index is only valid at type level" $ unparseExpression x)) expToVar mIndex
  isHeliumPreFork <- rejectUnsetIndex
  pure . MS.snoc parPath $ case idx of
    SAddress a _ -> MS.Index . BC.pack $ show a
    SIntegral i -> MS.Index . BC.pack $ show i
    SBool b -> MS.Index $ bool "false" "true" b
    SString s -> MS.Index . DT.encodeUtf8 $ T.pack s
    SBytes bs -> MS.Index bs  -- bytes32 keys in mappings
    SReference path
      | isHeliumPreFork -> throw (invalidUnsetIndex path)  -- Preserve old buggy behavior for pre-fork blocks
      | otherwise -> MS.Index . BC.pack $ "0"  -- Uninitialized storage defaults to 0
    _ -> throw (TypeError "invalid index" $ T.unpack (renderValueShallow idx))
expToPath (CC.MemberAccess _ parent field) = do
  apt <- do
    parvar <- expToVar parent
    case parvar of
      _ -> expToPath parent
  return . MS.snoc apt . MS.Field $ BC.pack $ labelToString field
expToPath x = throw (TypeError "expression is not a storage location" (unparseExpression x))

expToVar :: MonadSM m => CC.Expression -> m Variable
expToVar x = do
  -- liftIO $ putStrLn $ C.cyan $ "expToVar: " ++ show x
  -- charged before evaluating, so an expression that never finishes (constants
  -- defined in terms of each other) runs out of gas
  decrementGas 1
  expToVar' x

expressionTypeFor :: MonadSM m => CC.Expression -> m (Maybe SVMType.Type)
expressionTypeFor expression | isIntegerLiteral expression = pure $ Just $ SVMType.Int Nothing Nothing
expressionTypeFor expression = do
  frame <- getCurrentCallInfo
  let types = M.mapMaybe (\case TypedVariable t _ -> Just t; _ -> Nothing) (NE.head $ localVariables frame)
  pure $ expressionType (codeCollection frame) (currentContract frame) types expression

arithmeticValue :: MonadSM m => CC.Expression -> m Value
arithmeticValue expression = do
  variable <- expToVar expression
  value <- getVar variable
  case (variable, value) of
    (TypedVariable _ _, _) -> pure value
    (_, SIntegral _) | not (isIntegerLiteral expression) -> expressionTypeFor expression >>= \case
      Just t@(SVMType.Int (Just False) _) -> enforceUnsignedType t value
      _ -> pure value
    _ -> pure value

isUnsignedValue :: Value -> Bool
isUnsignedValue SUnsigned{} = True
isUnsignedValue _ = False

checkUnsignedOperands :: MonadSM m => CC.Expression -> Value -> CC.Expression -> Value -> m Bool
checkUnsignedOperands left a right b = do
  unsigned <- if isUnsignedValue a || isUnsignedValue b then pure True else
    if unset a || unset b then do
      ta <- expressionTypeFor left
      tb <- expressionTypeFor right
      pure $ unsignedType ta || unsignedType tb
    else pure False
  when unsigned $ forM_ [a, b] $ \case
    SIntegral n -> void $ pure $! unsignedInteger n
    _ -> pure ()
  pure unsigned
  where
    unset SNULL = True
    unset SReference{} = True
    unset _ = False
    unsignedType (Just (SVMType.Int (Just False) _)) = True
    unsignedType _ = False

decrementGas :: MonadSM m => Gas -> m ()
decrementGas = chargeBuiltinGas

expToVar' :: MonadSM m => CC.Expression -> m Variable
expToVar' (CC.NumberLiteral _ v Nothing) = return . Constant $ SInteger v
expToVar' (CC.NumberLiteral _ v (Just nu)) =
  case nu of
    CC.Wei -> return . Constant $ SInteger v
    CC.Szabo -> return . Constant $ SInteger (v * (10 ^ (12 :: Integer)))
    CC.Finney -> return . Constant $ SInteger (v * (10 ^ (15 :: Integer)))
    CC.Ether -> return . Constant $ SInteger (v * (10 ^ (18 :: Integer)))
expToVar' (CC.StringLiteral _ s) = return $ Constant $ SString s
expToVar' (CC.DecimalLiteral _ v) = return $ Constant $ SDecimal $ CC.unwrapDecimal v
expToVar' (CC.AddressLiteral _ a) = return $ Constant $ SAddress a False
expToVar' (CC.BoolLiteral _ b) = return $ Constant $ SBool b
expToVar' (CC.HexaLiteral _ a) = return $ Constant $ SBytes $ either ((throw . ParseError "Couldn't parse hexadecimal literal: ")) id . B16.decode $ DT.encodeUtf8 (labelToText a)
expToVar' (CC.ObjectLiteral _ fields) = do
  -- Convert each field expression to a variable
  fieldVars <- mapM expToVar fields
  return $ Constant $ SStruct (stringToLabel "") fieldVars
expToVar' (CC.InlineBoundsCheck _ mL mU expr) = do
  var <- expToVar expr
  value <- getIntForBoundsCheck var
  when (fromMaybe False $ (value <) <$> mL) $ throw (ArithmeticException "underflow: " (format (mL, value)))
  when (fromMaybe False $ (value >) <$> mU) $ throw (ArithmeticException "overflow: " (format (mU, value)))
  pure var
expToVar' (CC.Variable _ "bytes32ToString") = return $ Constant $ SHexDecodeAndTrim
expToVar' (CC.Variable _ "addressToAsciiString") = return $ Constant SAddressToAscii
expToVar' (CC.Variable _ "now") = Constant . SInteger . round . utcTimeToPOSIXSeconds . BlockHeader.timestamp . Env.blockHeader <$> getEnv
expToVar' (CC.Variable _ name) = do
  var <- getVariableOfName name
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  let constants = (contract ^. CC.constants) `M.union` (cc ^. CC.flConstants)
  -- Handle deferred constants (complex expressions evaluated on access)
  case var of
    Constant (SDeferredConstant constName) -> case M.lookup constName constants of
      Just constDecl -> evaluateConstant contract cc constDecl
      Nothing -> throw (UnknownConstant "deferred constant lookup" (labelToString constName))
    Constant value | Just declaration <- M.lookup name constants ->
      Constant <$> coerceUnsignedValue contract cc (declaration ^. CC.constType) value
    _ -> return var
expToVar' (CC.Unitary _ "-" e) = do
  var <- expToVar e
  original <- getVar var
  value <- getRealNum var
  case value of
    Left v -> pure . Constant $! integerResult (isUnsignedValue original) (negate v)
    Right v -> return $ Constant $ SDecimal $ v * (-1)
expToVar' expression@(CC.Unitary _ "~" e) = do
  value <- arithmeticValue e
  unsigned <- checkUnsignedOperands e value e value
  if unsigned then do
    n <- getIntVal value
    pure . Constant $! unsignedInteger (complement n)
  else throw (UnsupportedFeature "expression" (unparseExpression expression))
expToVar' (CC.PlusPlus _ e) = do
  var <- expToVar e
  original <- getVar var
  value <- getIntVal original

  logAssigningVariable $ SInteger value
  setVar var . integerResult (isUnsignedValue original) =<< Operators.integerAdd value 1
  return $ Constant $ integerResult (isUnsignedValue original) value
expToVar' (CC.Unitary _ "++" e) = do
  var <- expToVar e
  original <- getVar var
  value <- getIntVal original
  next <- integerResult (isUnsignedValue original) <$> Operators.integerAdd value 1
  logAssigningVariable next

  setVar var next
  return $ Constant next
expToVar' (CC.MinusMinus _ e) = do
  var <- expToVar e
  original <- getVar var
  value <- getIntVal original
  logAssigningVariable $ SInteger value
  setVar var . integerResult (isUnsignedValue original) =<< Operators.integerSubtract value 1
  return $ Constant $ integerResult (isUnsignedValue original) value
expToVar' (CC.Unitary _ "--" e) = do
  var <- expToVar e
  original <- getVar var
  value <- getIntVal original
  next <- integerResult (isUnsignedValue original) <$> Operators.integerSubtract value 1
  logAssigningVariable next
  setVar var next
  return $ Constant next
expToVar' (CC.Binary _ "+=" lhs rhs) = addAndAssign lhs rhs
expToVar' (CC.Binary _ "-=" lhs rhs) = binopAssign' "binopAssign'" Operators.integerSubtract Operators.decimalSubtract Operators.decimalIntegerSubtract Operators.integerDecimalSubtract lhs rhs
expToVar' (CC.Binary _ "*=" lhs rhs) = binopAssign' "binopAssign'" Operators.integerMultiply Operators.decimalMultiply Operators.decimalIntegerMultiply Operators.integerDecimalMultiply lhs rhs
expToVar' (CC.Binary _ "/=" lhs rhs) = do
  rhs' <- getRealNum =<< expToVar rhs
  either Operators.checkDivisor Operators.checkDivisor rhs'
  binopDivide lhs rhs
expToVar' (CC.Binary _ "%=" lhs rhs) = do
  rhs' <- getRealNum =<< expToVar rhs
  either Operators.checkDivisor Operators.checkDivisor rhs'
  binopAssign' "binopAssign'" Operators.integerRemainder Operators.decimalRemainder Operators.decimalIntegerRemainder Operators.integerDecimalRemainder lhs rhs
expToVar' (CC.Binary _ "|=" lhs rhs) = binopAssign Operators.integerOr lhs rhs
expToVar' (CC.Binary _ "&=" lhs rhs) = binopAssign Operators.integerAnd lhs rhs
expToVar' (CC.Binary _ "^=" lhs rhs) = binopAssign Operators.integerXor lhs rhs
expToVar' (CC.Binary _ ">>=" lhs rhs) = do
  binopAssign Operators.integerShiftRight lhs rhs
expToVar' (CC.Binary _ "<<=" lhs rhs) = do
  binopAssign Operators.integerShiftLeftAssign lhs rhs
expToVar' (CC.Binary _ ">>>=" lhs rhs) = do
  binopAssign Operators.integerUnsignedShiftRight lhs rhs
expToVar' (CC.MemberAccess _ (CC.FunctionCall _ (CC.Variable _ "type") [CC.Variable _ name]) "runTimeCode") = do
  (_, cc) <- getCurrentCodeCollection
  return $
    Constant $
      SString $ case M.lookup name $ cc ^. CC.contracts of -- (_contracts cc) of
        Just contract -> unparseContract contract
        _ -> throw (FailedToAttainRunTimCode "Failed to get contract runtime code " (labelToString name))
expToVar' (CC.MemberAccess _ (CC.Variable _ "Util") "bytes32ToString") = do
  return $ Constant $ SHexDecodeAndTrim
expToVar' (CC.MemberAccess _ (CC.Variable _ "Util") "b32") = do
  --TODO- remove this hardcoded case
  return $ Constant $ SFunction "identity" Nothing
expToVar' (CC.MemberAccess _ (CC.Variable _ "string") "concat") = do
  return $ Constant $ SStringConcat
expToVar' x@(CC.MemberAccess _ expr name) = do
  var <- expToVar expr
  val <- getMemberBase var
  case (val, name) of
    (SEnum enumName, _) -> do
      contract' <- getCurrentContract
      let maybeEnumValues = M.lookup enumName $ contract' ^. CC.enums
      case maybeEnumValues of
        Nothing -> do
          cc <- getCurrentCodeCollection
          let maybeEnumValues' = M.lookup enumName $ (snd cc) ^. CC.flEnums
              !enumVals' = fromMaybe (throw (MissingType "Enum nonexistent type" (labelToString enumName))) maybeEnumValues'
              !num' = maybe (throw (MissingType "Enum nonexistent member" (format (enumName, name)))) fromIntegral (name `elemIndex` fst enumVals')
          return $ Constant $ SEnumVal enumName name num'
        Just enumVals -> do
          let !num = maybe (throw (MissingType "Enum nonexistent member" (format (enumName, name)))) fromIntegral (name `elemIndex` fst enumVals)
          return $ Constant $ SEnumVal enumName name num
    (SBuiltinVariable "msg", "sender") -> (Constant . ((flip SAddress) False) . Env.sender) <$> getEnv
    (SBuiltinVariable "msg", "data") -> do
      callInfo <- getCurrentCallInfo
      argVals <- traverse getVar (callArguments callInfo)
      return . Constant $ SVariadic argVals
    (SBuiltinVariable "msg", "sig") -> do
      functionName <- getCurrentFunctionName
      return . Constant $ SString (labelToString functionName)
    (SBuiltinVariable "tx", "origin") -> (Constant . ((flip SAddress) False) . Env.origin) <$> getEnv
    (SStruct structName theMap, fieldName) -> case M.lookup fieldName theMap of
      Nothing -> throw (MissingField "struct member access" (labelToString fieldName))
      Just v -> typedStructField var structName fieldName v
    (SContractDef contractName', constName) -> do
      --TODO- move all variable name resolution by contract to a function
      (_, cc) <- getCurrentCodeCollection
      cont <- case M.lookup contractName' $ cc ^. CC.contracts of
        Nothing -> throw (MissingType "contract function lookup" (labelToString contractName'))
        Just ct -> pure ct
      case constName `M.lookup` CC._functions cont of
        Just _ -> return $ Constant . SFunction constName $ Just cont
        Nothing -> case constName `M.lookup` CC._constants cont of
          Nothing -> case constName `M.lookup` (cc ^. CC.flConstants) of
            Just declaration -> evaluateConstant cont cc declaration
            Nothing -> case constName `M.lookup` CC._structs cont of
              Just _ -> pure . Constant $ SStructDef constName
              Nothing -> case constName `M.lookup` CC._storageDefs cont of
                Just _ -> do
                  -- Storage variables from parent contracts are stored in the current contract
                  return . Constant . SReference $ MS.singleton $ BC.pack $ labelToString constName
                Nothing -> throw (UnknownConstant "member access" (labelToString contractName' ++ "." ++ labelToString constName))
          Just declaration -> evaluateConstant cont cc declaration
    (SBuiltinVariable "block", "proposer") -> do
      env' <- getEnv
      let acc = Env.proposer env'
      return $ Constant (flip SAddress False acc)
    (SBuiltinVariable "block", "timestamp") -> do
      env' <- getEnv
      let baseTimestamp = utcTimeToPOSIXSeconds $ BlockHeader.timestamp $ Env.blockHeader env'
      return $ Constant $ SInteger $ round baseTimestamp
    (SBuiltinVariable "block", "number") -> (Constant . SInteger . BlockHeader.number . Env.blockHeader) <$> getEnv
    (SBuiltinVariable "block", "coinbase") -> Constant . flip SAddress False . Env.proposer <$> getEnv
    (SBuiltinVariable "block", "prevProposer") -> Constant . flip SAddress False . pfProposer <$> getPrevBlockFacts
    (SBuiltinVariable "block", "prevIntendedProposer") -> Constant . flip SAddress False . pfIntendedProposer <$> getPrevBlockFacts
    (SBuiltinVariable "block", "prevRound") -> Constant . SInteger . pfRound <$> getPrevBlockFacts
    -- Only V1 headers have these fields; the getters cover every header version.
    (SBuiltinVariable "block", "difficulty") ->
      (Constant . SInteger . BlockHeader.getBlockDifficulty . Env.blockHeader) <$> getEnv
    (SBuiltinVariable "block", "gaslimit") ->
      (Constant . SInteger . BlockHeader.getBlockGasLimit . Env.blockHeader) <$> getEnv
    (SBuiltinVariable "block", "chainid") ->
      return $ Constant $ SInteger (Conf.networkID (networkConfig ethConf))
    (SBuiltinVariable "abi", "encode") -> return $ Constant $ SFunction "abiEncode" Nothing
    (SBuiltinVariable "abi", "decode") -> return $ Constant $ SFunction "abiDecode" Nothing
    (SBuiltinVariable "abi", "encodePacked") -> return $ Constant $ SFunction "abiEncodePacked" Nothing
    (SBuiltinVariable "super", method) -> do
      ctract <- getCurrentContract
      (_, cc) <- getCurrentCodeCollection
      let parents' = either (throw . fst) id $ CC.getParents cc ctract
      case filter (elem method . M.keys . CC._functions) parents' of
        [] -> throw (TypeError "cannot use super without a parent contract" $ format (method, ctract ^. CC.contractName))
        (p:_) -> case M.lookup method $ CC._functions p of
          Nothing -> throw (InternalError (concat
            [ "Haskell has duped us - could not find "
            , labelToString method
            , " inside parent contract: "
            ] ++ (format $ M.keys $ p ^. CC.functions)))
          Just _ -> pure . Constant . SFunction method $ Just p
    (SAddress a _, n) -> evaluateAddressMember a False n
    (SContractItem a _, n) -> evaluateAddressMember a False n
    (SContract _ a, n) -> evaluateAddressMember a True n
    (r@(SReference _), "push") -> return $ Constant $ SPush r Nothing
    (a@(SArray _ _), "push") -> return $ Constant $ SPush a (Just var)
    (SNULL, "push") -> case var of
      Constant r -> pure . Constant $ SPush r Nothing
      _ -> pure . Constant $ SPush (SArray undeterminedType V.empty) (Just var)
    (SArray _ theVector, "length") -> return $ Constant $ SUnsigned $ fromIntegral $ V.length theVector
    (SString s, "length") -> Constant . SUnsigned . fromIntegral <$> Metered.stringLength (T.pack s)
    (SBytes bs, "length") -> return . Constant . SUnsigned . fromIntegral $ B.length bs
    (SNULL, "length") -> return . Constant $ SUnsigned 0
    (SReference p, itemName) -> placeIn var (MS.snoc p $ MS.Field $ BC.pack $ labelToString itemName) (Just itemName)
    ((SUserDefined alias notSure actualType), "wrap") -> return . Constant $ (SUserDefined alias notSure actualType) -- return $ Constant . SUserDefined alias val actualType
    (SNULL, _) -> return $ Constant SNULL
    m -> throw (TypeError ("illegal member access: " ++ (unparseExpression x)) ("parsed as " ++ format (renderValueShallow (fst m), snd m) ++ "with full exp" ++ unparseExpression x))
expToVar' x@(CC.IndexAccess _ _ (Nothing)) = throw (MissingField "index value cannot be empty" (unparseExpression x))
-- TODO(tim): When this is a string constant, we can index into the string directly for SInteger
expToVar' x@(CC.IndexAccess _ parent (Just mIndex)) = do
  var <- expToVar parent

  case var of
    (Constant (SReference _)) -> Constant . SReference <$> expToPath x
    --    (Constant (SArray theVector)) -> do
    _ -> do
      theIndex <- getVar =<< expToVar mIndex
      case var of
        TypedVariable (SVMType.Mapping _ keyType _ _ _) _ -> void $ enforceUnsignedType keyType theIndex
        _ -> pure ()
      val <- getVar var
      case (val, theIndex) of
        (SArray elementT theVector, SIntegral i) -> do
          if i < 0 || i >= fromIntegral (length theVector)
            then throw (IndexOutOfBounds ("index value was " ++ (format i) ++ ", but the array length was " ++ (format $ length theVector)) $ unparseExpression x)
            else arrayElement var elementT $ theVector V.! fromIntegral i
        (SBytes bs, SIntegral i) -> case bs B.!? fromIntegral i of
          Just w -> pure . Constant . SIntegral $ fromIntegral w
          Nothing -> throw (IndexOutOfBounds ("index value was " ++ (format i) ++ ", but the bytes length was " ++ (format $ B.length bs)) $ unparseExpression x)
        (SVariadic theList, SIntegral i) -> case theList !? fromInteger i of
          Just v -> pure $ Constant v
          Nothing -> throw (IndexOutOfBounds ("index out of range: " ++ (format i)) $ unparseExpression x)
        (SMap _ _ theMap, _) -> case theMap M.!? theIndex of
          Just v -> typedElement var v
          Nothing | TypedVariable (SVMType.Mapping _ _ valueType _ _) _ <- var -> do
            contract <- getCurrentContract
            (_, cc) <- getCurrentCodeCollection
            defVal <- createDefaultValue cc contract valueType >>= enforceUnsignedType valueType
            typedVariable valueType (Constant defVal)
          Nothing -> traverse getVar (fmap fst . uncons $ M.elems theMap) >>= \case
            Nothing -> pure $ Constant SNULL
            Just SIntegral{} -> pure $ Constant $ SInteger 0
            Just SString{} -> pure $ Constant $ SString ""
            Just SDecimal{} -> pure $ Constant $ SDecimal 0.0
            Just SBool{} -> pure $ Constant $ SBool False
            Just (SAddress _ p) -> pure $ Constant $ SAddress 0x0 p
            Just (SStruct n _) -> pure $ Constant $ SStruct n M.empty
            Just (SEnumVal t n _) -> pure $ Constant $ SEnumVal t n 0
            Just (SArray t _) -> pure $ Constant $ SArray t mempty
            Just (SContractItem _ n) -> pure $ Constant $ SContractItem 0x0 n
            Just (SMap k v _) -> pure $ Constant $ SMap k v M.empty
            _ -> throw (TypeError "Type of Mapping not allowed" (format [(renderValueShallow key, value) | (key, value) <- M.toList theMap]))
        (SReference _, _) -> expToPath x >>= \path -> placeIn var path Nothing
        _ -> throw (TypeError "unsupported types for index access" $ format (renderValueShallow val, renderValueShallow theIndex, T.pack (unparseExpression x)))
--    _ -> error $ "unknown case in expToVar' for IndexAccess: " ++ show var

expToVar' (CC.Binary _ "+" expr1 expr2) = expToVarAdd expr1 expr2
expToVar' (CC.Binary _ "-" expr1 expr2) = expToVarArith "expToVarArith" Operators.integerSubtract Operators.decimalSubtract Operators.decimalIntegerSubtract Operators.integerDecimalSubtract expr1 expr2
expToVar' (CC.Binary _ "*" expr1 expr2) = expToVarArith "expToVarArith" Operators.integerMultiply Operators.decimalMultiply Operators.decimalIntegerMultiply Operators.integerDecimalMultiply expr1 expr2
expToVar' (CC.Binary _ "/" expr1 expr2) = do
  rhs <- getRealNum =<< expToVar expr2
  either Operators.checkDivisor Operators.checkDivisor rhs
  expToVarDivide expr1 expr2
--modified to use decimal division
expToVar' (CC.Binary _ "%" expr1 expr2) = do
  rhs <- getRealNum =<< expToVar expr2
  either Operators.checkDivisor Operators.checkDivisor rhs
  expToVarArith "expToVarArith" Operators.integerRemainder Operators.decimalRemainder Operators.decimalIntegerRemainder Operators.integerDecimalRemainder expr1 expr2
expToVar' (CC.Binary _ "|" expr1 expr2) = expToVarInteger expr1 Operators.integerOr expr2 SInteger
expToVar' (CC.Binary _ "&" expr1 expr2) = expToVarInteger expr1 Operators.integerAnd expr2 SInteger
expToVar' (CC.Binary _ "^" expr1 expr2) = expToVarInteger expr1 Operators.integerXor expr2 SInteger
expToVar' (CC.Binary _ "**" expr1 expr2) = expToVarInteger expr1 Operators.integerPower expr2 SInteger
expToVar' (CC.Binary _ "<<" expr1 expr2) = expToVarInteger expr1 Operators.integerShiftLeft expr2 SInteger
expToVar' (CC.Binary _ ">>" expr1 expr2) = expToVarInteger expr1 Operators.integerShiftRight expr2 SInteger
expToVar' (CC.Binary _ ">>>" expr1 expr2) = expToVarInteger expr1 Operators.integerUnsignedShiftRight expr2 SInteger
expToVar' (CC.Unitary _ "!" expr) = do
  (Constant . SBool . not) <$> (getBool =<< expToVar expr)
expToVar' (CC.Unitary _ "delete" expr) = do
  p <- expToVar expr
  deleteVar p
  return $ Constant SNULL
expToVar' (CC.Binary _ "!=" expr1 expr2) = do
  --TODO- generalize all of these Binary operations to a single function
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  ctract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  onTraced $ liftIO $ putStrLn $ "            %%%% val1 = " ++ show val1 ++ "\n            %%%% val2 = " ++ show val2
  Operators.comparison (valueSize val1) (valueSize val2)
  return . Constant . SBool . not $ valEquals ctract cc val1 val2
expToVar' (CC.Binary _ "==" expr1 expr2) = do
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  ctract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  logVals val1 val2
  Operators.comparison (valueSize val1) (valueSize val2)
  return . Constant . SBool $ valEquals ctract cc val1 val2
expToVar' (CC.Binary _ "<" expr1 expr2) = do
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  logVals val1 val2
  Operators.comparison (valueSize val1) (valueSize val2)
  case (defaultToInt val1, defaultToInt val2) of
    (SIntegral i1, SIntegral i2) -> return $ Constant $ SBool $ i1 < i2
    (SDecimal v1, SDecimal v2) -> return $ Constant $ SBool $ v1 < v2
    _ -> throw (TypeError "binary '<' on non-ints" $ format (renderValueShallow val1, renderValueShallow val2))
expToVar' (CC.Binary _ ">" expr1 expr2) = do
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  logVals val1 val2
  Operators.comparison (valueSize val1) (valueSize val2)
  case (defaultToInt val1, defaultToInt val2) of
    (SIntegral i1, SIntegral i2) -> return $ Constant $ SBool $ i1 > i2
    (SDecimal v1, SDecimal v2) -> return $ Constant $ SBool $ v1 > v2
    _ -> throw (TypeError "binary '>' on non-ints" $ format (renderValueShallow val1, renderValueShallow val2))
expToVar' (CC.Binary _ ">=" expr1 expr2) = do
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  logVals val1 val2
  Operators.comparison (valueSize val1) (valueSize val2)
  case (defaultToInt val1, defaultToInt val2) of
    (SIntegral i1, SIntegral i2) -> return $ Constant $ SBool $ i1 >= i2
    (SDecimal v1, SDecimal v2) -> return $ Constant $ SBool $ v1 >= v2
    _ -> throw (TypeError "binary '>=' used on non-ints" $ format (renderValueShallow val1, renderValueShallow val2))
expToVar' (CC.Binary _ "<=" expr1 expr2) = do
  val1 <- getVar =<< expToVar expr1
  val2 <- getVar =<< expToVar expr2
  logVals val1 val2
  Operators.comparison (valueSize val1) (valueSize val2)
  case (defaultToInt val1, defaultToInt val2) of
    (SIntegral i1, SIntegral i2) -> return $ Constant $ SBool $ i1 <= i2
    (SDecimal v1, SDecimal v2) -> return $ Constant $ SBool $ v1 <= v2
    _ -> throw (TypeError "binary '<=' used on non-ints" $ format (renderValueShallow val1, renderValueShallow val2))
expToVar' (CC.Binary _ "&&" expr1 expr2) = do
  b1 <- getBool =<< expToVar expr1

  -- Only evaluate expr2 if b1 is True, otherwise return False
  if b1
    then do
      b2 <- getBool =<< expToVar expr2
      logVals b1 b2
      return $ Constant $ SBool b2
    else return $ Constant $ SBool False
expToVar' (CC.Binary _ "||" expr1 expr2) = do
  b1 <- getBool =<< expToVar expr1

  -- Only evaluate expr2 if b1 is False, otherwise return True
  if b1
    then return $ Constant $ SBool True
    else do
      b2 <- getBool =<< expToVar expr2
      logVals b1 b2
      return $ Constant $ SBool b2
expToVar' (CC.TupleExpression _ exps) = do
  -- Or should STuple be a Vector of Maybe?
  vars <- for exps $ maybe (return $ Constant SNULL) $ expToVar
  return $ Constant $ STuple $ V.fromList vars
expToVar' (CC.ArrayExpression _ exps) = do
  -- an element holds the value its variable had here, not the variable's cell
  let snapshot var = case var of
        Variable _ cell -> Constant <$> (inMemory Nothing =<< liftIO (readIORef cell))
        TypedVariable t inner -> TypedVariable t <$> snapshot inner
        Constant value -> Constant <$> inMemory Nothing value
  vars <- for exps $ snapshot <=< expToVar
  --  return $ Constant $ SArray (error "array type from array literal not known") $ V.fromList vars
  return $ Constant $ SArray undeterminedType $ V.fromList vars
expToVar' expression@(CC.Ternary _ condition expr1 expr2) = do
  inferred <- expressionTypeFor expression
  unsigned <- case inferred of
    Just (SVMType.Int (Just False) _) -> pure True
    Nothing -> do
      ta <- expressionTypeFor expr1
      tb <- expressionTypeFor expr2
      pure $ case (ta, tb) of
        (Just (SVMType.Int (Just False) _), Just (SVMType.Int Nothing _)) -> True
        (Just (SVMType.Int Nothing _), Just (SVMType.Int (Just False) _)) -> True
        (Just (SVMType.Int (Just False) _), Just (SVMType.Int (Just False) _)) -> True
        _ -> False
    _ -> pure False
  c <- getBool =<< expToVar condition
  result <- expToVar $ if c then expr1 else expr2
  if unsigned then do
    let typ = SVMType.Int (Just False) Nothing
    void $ getVar result >>= enforceUnsignedType typ
    typedVariable typ result
  else pure result
expToVar' (CC.FunctionCall _ (CC.NewExpression _ SVMType.Bytes {} _) args) = do
  case args of
    [a] -> do
      len <- getInt =<< expToVar a
      Metered.allocateBytes len
      return . Constant . SBytes $ B.replicate (fromIntegral len) 0
    _ -> throw (ArityMismatch "newBytes" 1 (length args))
expToVar' (CC.FunctionCall _ (CC.NewExpression _ (SVMType.Array {SVMType.entry = t}) _) args) = do
  case args of
    [a] -> do
      len <- getInt =<< expToVar a
      ctract <- getCurrentContract
      cc <- snd <$> getCurrentCodeCollection
      -- each element is charged for every field of its default value
      before <- _gasUsed <$> getGasInfo
      v <- createDefaultValueWith (decrementGas 1) cc ctract t >>= enforceUnsignedType t
      Gas fields <- subtract before . _gasUsed <$> getGasInfo
      Metered.allocate (len * max 1 fields)
      Constant . SArray t . V.fromList <$> traverse (const $ createVar v) [1..len]
    _ -> throw (ArityMismatch "new array" 1 (length args))
expToVar' (CC.FunctionCall _ (CC.NewExpression _ (SVMType.UnknownLabel contractName') Nothing) args) = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "Invalid contract creation during read-only access" $ "contractName: " ++ format contractName' ++ ", args: " ++ intercalate ", " (map unparseExpression args))
  creator <- getCurrentAddress
  (hsh, cc) <- getCurrentCodeCollection
  newAddress <- getNewAddress creator
  argVals <- argsToVals args
  typedHashes <- getCurrentCodeAddress >>= usesTypedHashes
  execResults <- create' typedHashes creator newAddress hsh cc contractName' argVals
  return $
    Constant $
      SContract contractName' $
          fromMaybe (throw (InternalError ("a call to create did not create an address: " ++ (maybe "no VM exception" (either displayException displayException) $ erException execResults)))) $
            erNewContractAddress execResults
expToVar' (CC.FunctionCall _ (CC.NewExpression _ (SVMType.UnknownLabel contractName') (Just saltExpression)) args) = do
  ro <- readOnly <$> getCurrentCallInfo
  when ro $ throw (InvalidWrite "Invalid contract creation during read-only access" $ "contractName: " ++ format contractName' ++ ", args: " ++ intercalate ", " (map unparseExpression args))
  creator <- getCurrentAddress
  (hsh, cc) <- getCurrentCodeCollection
  salt <- getVar =<< expToVar saltExpression
  argVals <- argsToVals args
  newAddress <- getNewAddressWithSalt creator salt hsh =<< rlpForkValues (SString (labelToString contractName') : argVals)
  $logDebugS "DEBUG" $ T.pack $ (show hsh) ++ "  " ++ show newAddress
  typedHashes <- getCurrentCodeAddress >>= usesTypedHashes
  execResults <- create' typedHashes creator newAddress hsh cc contractName' argVals
  onTraced $ do
    liftIO $
      putStrLn $
        concat
          [ C.cyan ">> Created salted contract:",
            "\n   code hash      " ++ C.yellow (show hsh),
            "\n   salt           " ++ C.yellow (show salt),
            "\n   creator        " ++ C.yellow (show creator),
            "\n   arguments      " ++ C.yellow (show argVals),
            "\n   salted address " ++ C.yellow (show newAddress)
          ]
  return $
    Constant $
      SContract contractName' $
          fromMaybe (throw (InternalError ("a call to create did not create an address: " ++ (maybe "no VM exception" (either displayException displayException) $ erException execResults)))) $
            erNewContractAddress execResults
-- Handle type cast function calls like uint256(x), int128(x), bytes32(x), etc.
expToVar' (CC.FunctionCall _ (CC.Variable _ name) args)
  | ("uint" `T.isPrefixOf` name && T.all isDigit (T.drop 4 name)) ||
    ("int" `T.isPrefixOf` name && T.all isDigit (T.drop 3 name)) ||
    ("bytes" `T.isPrefixOf` name && not (T.null (T.drop 5 name)) && T.all isDigit (T.drop 5 name)) = do
      argVals <- argsToVals args
      case name of
        "bytes32" -> do
          currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
          -- Helium network ID = 114784819836269
          -- Blocks before 31000 on helium have TXs that relied on the buggy behavior, so preserve it there
          let isHeliumPreFork = Conf.networkID (networkConfig ethConf) == 114784819836269 && currentBlockNum < 31000
          if isHeliumPreFork
            then throw (UnknownVariable "getVariableOfName" ("bytes32" :: String))
            else Constant <$> callBuiltinFunction name argVals
        _ -> Constant <$> callBuiltinFunction name argVals

-- case to catch a using statement function like _x.add(3)

expToVar' (CC.FunctionCall _ e args) = do
      -- Evaluate args ONCE and keep both values and variables
      -- This avoids double-evaluation which could cause side effects
      argVarsRaw <- traverse expToVar args
      argVals <- argsToValsFromVars argVarsRaw
      -- Helium network ID = 114784819836269
      -- Pass-by-reference for memory arrays/structs is only enabled after fork block on helium
      -- Set to high value until network upgrade is coordinated
      currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
      let heliumPassByRefForkBlock = 33918 :: Integer
      let passByRefEnabled = not (Conf.networkID (networkConfig ethConf) == 114784819836269 && currentBlockNum < heliumPassByRefForkBlock)
      let argVars = if passByRefEnabled then argVarsRaw else []
      case e of -- FunctionCall Special Case when calling a function via Member Access
        (CC.MemberAccess _ (CC.Variable _ "Util") _) -> regularFunctionCall e args argVals argVars Nothing --Because of the hardcoded Util functions
        (CC.MemberAccess ctx' expr name) -> do
          var1 <- expToVar expr
          val1 <- getMemberBase var1
          case (val1, name) of
            (SAddress addr _, "derive") -> do
              hsh <- getCodeHashForDerivation addr
              let (salt, args'') = case argVals of
                    (SString s:SString n:vs) -> (s,) . (SString n:) $ case reverse vs of
                      SVariadic v : rest -> reverse rest ++ v
                      _ -> vs
                    _ -> throw (TypeError "derive: first two arguments must be contract name and salt " $ intercalate ", " (map unparseExpression args))
              encodedArgs <- rlpForkValues args''
              let newAddress =
                    getNewAddressWithSalt_unsafe
                      addr
                      salt
                      (keccak256ToByteString hsh)
                      encodedArgs
              onTraced $ do
                liftIO $
                  putStrLn $
                    concat
                      [ C.cyan ">> Deriving salted contract:",
                        "\n   code hash      " ++ C.yellow (show hsh),
                        "\n   salt           " ++ C.yellow (show salt),
                        "\n   input address  " ++ C.yellow (show addr),
                        "\n   arguments      " ++ C.yellow (show argVals),
                        "\n   salted address " ++ C.yellow (show newAddress)
                      ]
              return . Constant $ SAddress newAddress False
            (SAddress toAddress _, "delegatecall") -> do
              let (funcName, args') = case argVals of
                    (SString fname : a) -> (fname, a)
                    _ -> throw (TypeError "delegate call needs first argument to be a string" $ intercalate ", " (map unparseExpression args))
              fromAddress <- getCurrentAddress
              res <- call' fromAddress toAddress CC.DelegateCall (stringToLabel funcName) (drop 1 args) args'
              case res of
                Just a -> return $ Constant a
                Nothing -> return $ Constant SNULL
            (SAddress toAddress _, "call") -> do
              let (funcName, args') = case argVals of
                    (SString fname : as) -> (fname, as)
                    _ -> throw (TypeError "call needs first argument to be a string" $ intercalate ", " (map unparseExpression args))
              fromAddress <- getCurrentAddress
              res <- call' fromAddress toAddress CC.RawCall (stringToLabel funcName) (drop 1 args) args'
              case res of
                -- TODO: call() should return (bool, variadic)... (Constant BBool , Constant a)
                Just a -> return $ Constant a
                Nothing -> return $ Constant SNULL
            (SAddress toAddress _, "staticcall") -> do
              let (funcName, args') = case argVals of
                    (SString fname : a) -> (fname, a)
                    _ -> throw (TypeError "staticcall needs first argument to be a string" $ intercalate ", " (map unparseExpression args))
              fromAddress <- getCurrentAddress
              res <- withStaticCallInfo $ call' fromAddress toAddress CC.RawCall (stringToLabel funcName) (drop 1 args) args'
              case res of
                Just a -> return $ Constant a
                Nothing -> return $ Constant SNULL
            (SAddress addr _, itemName) -> regularFunctionCall e args argVals argVars $ Just (return $ Constant $ SContractItem addr itemName)
            (SDecimal v, "truncate") -> case argVals of
              (SIntegral n:_) -> return . Constant $ SDecimal $ roundTo' truncate (fromInteger n) v
              _ -> throw (InvalidArguments ("truncate() called with non-integer value as argument") (format (map renderValueShallow argVals)))
            (SContractDef _, _) -> regularFunctionCall e args argVals argVars Nothing
            _ -> do
              ctrct <- getCurrentContract
              cc <- snd <$> getCurrentCodeCollection
              contracts <- CC._contracts . snd <$> getCurrentCodeCollection
              let usingContracts = mapMaybe
                    (flip M.lookup contracts . CC._usingContract)
                    (ctrct ^. CC.usings ++ cc ^. CC.flUsings)
              case mapMaybe (\y -> y <$ M.lookup name (y ^. CC.functions)) usingContracts of
                [] -> regularFunctionCall e args argVals argVars Nothing
                c:_ -> regularFunctionCall
                  (CC.MemberAccess ctx' (CC.Variable ctx' $ c ^. CC.contractName) name)
                  (expr : args) (val1 : argVals) (var1 : argVars) Nothing
        _ -> regularFunctionCall e args argVals argVars Nothing
      where
        regularFunctionCall :: MonadSM m => CC.Expression -> CC.ArgList -> ValList -> [Variable] -> Maybe (m Variable) -> m Variable
        regularFunctionCall expr argExps argVals argVars mSCI = do
          var <- case mSCI of
            Just sci -> sci
            Nothing -> expToVar' expr
          case var of
            Constant (SReference (MS.StoragePath pieces)) -> do
              val' <- getVar $ Constant $ SReference $ MS.StoragePath $ init pieces
              case (val', last pieces) of
                (SContract _ toAddress, MS.Field funcName) -> do
                  fromAddress <- getCurrentAddress
                  res <- call' fromAddress toAddress CC.DefaultCall (stringToLabel $ BC.unpack funcName) argExps argVals
                  case res of
                    Just v -> return $ Constant $ v
                    Nothing -> return $ Constant SNULL
                (SAddress toAddress _, MS.Field funcName) -> do
                  fromAddress <- getCurrentAddress
                  res <- call' fromAddress toAddress CC.DefaultCall (stringToLabel $ BC.unpack funcName) argExps argVals
                  case res of
                    Just v -> return $ Constant $ v
                    Nothing -> return $ Constant SNULL
                x -> throw (TypeError "storage value is not callable" (format x))
            Constant (SFunction name Nothing) -> Constant <$> callBuiltinFunction name argVals
            Constant (SFunction funcName (Just contract')) -> do
              ro <- readOnly <$> getCurrentCallInfo
              address <- getCurrentAddress
              codeAddr <- getCurrentCodeAddress
              (hsh, cc) <- getCurrentCodeCollection
              -- Use runTheCallWithVars for internal calls to enable pass-by-reference for memory arrays/structs
              res <- case M.lookup funcName $ contract' ^. CC.functions of
                Just func -> if (CC._funcIsFree func)
                  then do
                    validateFunctionArguments cc contract' funcName argExps func argVals >>= \case
                      Just (mo, argVals') -> runTheCallWithVars address codeAddr contract' funcName hsh cc mo argVals' argVars (validatedCallMode func argVals') ro True
                      Nothing -> runTheCallWithVars address codeAddr contract' funcName hsh cc func argVals argVars (NeedsValidation argExps) ro True
                  else do
                    validateFunctionArguments cc contract' funcName argExps func argVals >>= \case
                      Just (mo, argVals') -> runTheCallWithVars address codeAddr contract' funcName hsh cc mo argVals' argVars (validatedCallMode func argVals') ro False
                      Nothing -> case M.lookup funcName $ cc ^. CC.flFuncs of
                        Just ff -> do
                          validateFunctionArguments cc contract' funcName argExps ff argVals >>= \case
                            Just (mo, argVals') -> runTheCallWithVars address codeAddr contract' funcName hsh cc mo argVals' argVars (validatedCallMode ff argVals') ro True
                            Nothing -> runTheCallWithVars address codeAddr contract' funcName hsh cc func argVals argVars (NeedsValidation argExps) ro False
                        Nothing -> runTheCallWithVars address codeAddr contract' funcName hsh cc func argVals argVars (NeedsValidation argExps) ro False
                Nothing -> throw (UnknownFunction "regularFunctionCall/SFunction" (labelToString funcName))
              return . Constant . fromMaybe SNULL $ res
            Constant (SStructDef structName) -> do
              contract' <- getCurrentContract
              (_, cc) <- getCurrentCodeCollection
              let !defs =
                    fromMaybe (throw (MissingType "struct constructor not found" (labelToString structName))) $
                      M.lookup structName (contract' ^. CC.structs) <|> M.lookup structName (cc ^. CC.flStructs)
              -- Each field holds what it was given as memory holds it.
              fields <- for (zipStructFields defs argVals) $ \(field, value) ->
                (field,) . Constant <$> inMemory (lookup field [(n, CC.fieldTypeType t) | (n, t, _) <- defs]) value
              return . Constant . SStruct structName $ M.fromList fields
            Constant (SContractDef contractName') -> do
              convertedArgs <- Builtin.contractCast argVals
              case convertedArgs of
                [SIntegral address] ->
                  --TODO- clean up this ambiguity between SAddress and SInteger....
                  return $ Constant $ SContract contractName' $ fromInteger address
                [SAddress address _] ->
                  return $ Constant $ SContract contractName' address
                [SContract _ addr] ->
                  return $ Constant $ SContract contractName' $ addr
                _ -> throw (TypeError "contract variable creation" $ format (map renderValueShallow argVals))

            -- Transfer wei, throw error on failure no return on success
            -- TODO: When gas gets more implemented ensure that this function does not
            --       consume more than 2300 gas
            Constant (SContractItem address' "transfer") -> do
              ro <- readOnly <$> getCurrentCallInfo
              when ro $ throw (InvalidWrite "Invalid balance transfer during read-only access" (show address'))
              from <- getCurrentAddress
              case argVals of
                [SIntegral amount] -> do
                  res <- pay "built-in transfer function" from address' amount
                  case res of
                    True -> return $ Constant SNULL
                    _ -> do
                      balance <- addressStateBalance <$> A.lookupWithDefault (A.Proxy :: A.Proxy AddressState) from
                      throw (PaymentError amount (show address', balance))
                _ -> throw (TypeError "transfer arguments" $ format (map renderValueShallow argVals))

            -- Send Wei return bool on failure or success
            -- TODO: When gas gets more implemented ensure that this function does not
            --       consume more than 2300 gas
            Constant (SContractItem address' "send") -> do
              ro <- readOnly <$> getCurrentCallInfo
              when ro $ throw (InvalidWrite "Invalid balance transfer during read-only access" (show address'))
              from <- getCurrentAddress
              success <- case argVals of
                [SIntegral amount] -> do
                  res <- pay "built-in send function" from address' amount
                  case res of
                    True -> return True
                    _ -> return False
                _ -> return False
              return . Constant $ SBool success
            Constant (SContractItem toAccount "code") -> do
              -- let namedFrom = accountToNamedAccount' from --convert to a namedAccount to verify everything is on the correct chain

              -- Collect a potential item to search
              searchTerms <- case argVals of
                -- catch only the SStrings
                [SString arguments] -> pure $ Just arguments
                -- Throw an error if too many arguments are passed
                as@(_:_:_) -> throw (TooManyCooks 1 (length as))
                --If nothing was given or something else, then just return the entire code
                _ -> pure $ Nothing
              --get only the contract containing the sweet succulent ContractF definition
              (!contract, _, _) <- getCodeAndCollection toAccount
              let codeSnippets :: [String]
                  codeSnippets =
                    case (fromMaybe "" searchTerms) of
                      --Unparse just the contract
                      "" -> [unparseContract contract]
                      term ->
                        --Search the full contract for the search term, retrieving the sourceAnnotation location of the part that was found
                        -- Check for and get the different parts of the contract
                        let termL = stringToLabel term
                            contrString =
                              case ((contract ^. CC.contractName) == termL) of
                                True -> Just $ unparseContract contract
                                False -> Nothing

                            constString =
                              case ((contract ^. CC.constants) M.!? termL) of
                                Just constF -> Just $ unparseConstant (termL, constF)
                                Nothing -> Nothing

                            storjString =
                              case ((contract ^. CC.storageDefs) M.!? termL) of
                                Just storjF -> Just $ unparseVar (termL, storjF)
                                Nothing -> Nothing

                            enumString =
                              case ((contract ^. CC.enums) M.!? termL) of
                                Just enumF -> Just $ unparseEnum (termL, fst enumF)
                                Nothing -> Nothing

                            structString =
                              case ((contract ^. CC.structs) M.!? termL) of
                                Just structF -> Just $ unparseStruct (termL, structF)
                                Nothing -> Nothing

                            eventString =
                              case ((contract ^. CC.events) M.!? termL) of
                                Just eventF -> Just $ unparseEvent (termL, eventF)
                                Nothing -> Nothing

                            funcString =
                              case ((contract ^. CC.functions) M.!? termL) of
                                Just funcF -> Just $ unparseFunc (termL, funcF)
                                Nothing -> Nothing

                            modString =
                              case ((contract ^. CC.modifiers) M.!? termL) of
                                Just modF -> Just $ unparseModifier (termL, modF)
                                Nothing -> Nothing
                         in --Remove all of the items that were found to contain nothing, this should leave just the items that we found
                            catMaybes [contrString, funcString, constString, storjString, enumString, eventString, structString, modString]
              Constant . SString <$> Builtin.contractCode codeSnippets -- Discourage creating/calling contract instances willy nilly
            Constant (SContractItem address itemName) -> do
              from <- getCurrentAddress
              result <- call' from address CC.DefaultCall itemName argExps argVals
              return . Constant . fromMaybe SNULL $ result
            Constant (SContractFunction address functionName) -> do
              from <- getCurrentAddress
              result <- call' from address CC.DefaultCall functionName argExps argVals
              return . Constant . fromMaybe SNULL $ result
            Constant (SEnum enumName) -> do
              case argVals of
                [SIntegral i] -> do
                  c <- getCurrentContract
                  case M.lookup enumName $ c ^. CC.enums of
                    Just theEnum -> do
                      case fst theEnum !? fromInteger i of
                        Nothing -> throw (TypeError "enum val out of range" $ format (map renderValueShallow argVals))
                        Just enumVal -> pure . Constant . SEnumVal enumName enumVal $ fromInteger i
                    Nothing -> do
                      (_, cc) <- getCurrentCodeCollection
                      let !theEnum' =
                            fromMaybe (throw (MissingType "enum constructor" (labelToString enumName))) $
                              M.lookup enumName $ cc ^. CC.flEnums
                      case fst theEnum' !? fromInteger i of
                        Nothing -> throw (TypeError "enum val out of range" $ format (map renderValueShallow argVals))
                        Just enumVal -> pure . Constant . SEnumVal enumName enumVal $ fromInteger i
                _ -> throw (TypeError "called enum constructor with improper args" $ format (map renderValueShallow argVals))
            Constant (SPush theArray mvar) -> Builtins.push theArray mvar argVals
            Constant SStringConcat -> do
                  when
                    ( any
                        ( \x -> case x of
                            (SString _) -> False
                            _ -> True
                        )
                        argVals
                    )
                    $ throw (TypeError "string concat" $ format (map renderValueShallow argVals))
                  let strs = (\x -> case x of (SString s) -> s; _ -> "") <$> argVals
                  Constant . SString <$> Builtin.stringConcat strs
            Constant SHexDecodeAndTrim ->
              case argVals of
                -- bytes should already be hex decoded when appropriate
                [SString s] -> Constant . SString <$> Builtin.bytes32ToString s
                _ -> throw (TypeError "bytes32ToString with incorrect arguments" $ format (map renderValueShallow argVals))
            Constant SAddressToAscii ->
              case argVals of
                [SAddress a _] -> Constant <$> stringCast a
                _ -> throw (TypeError "addressToAsciiString with incorrect arguments" $ format (map renderValueShallow argVals))
            -- It would be nice to reinterpret two element paths as a function.
            -- How can we get a to resolve to a local variable instead of a path?
            -- StorageItem [Field a, Field b] -> todo "reinterpret as a function

            _ -> throw (TypeError "cannot call non-function" $ format var)


expToVar' ep@(CC.Binary _ "=" dst@(CC.IndexAccess _ parent (Just indExp)) src) = do
  !srcVar <- expToVar src
  !srcVal <- getVar srcVar

  !pVar <- expToVar parent
  !pVal <- weakGetVar pVar
  case pVal of
    SArray elementT fs -> do
      indVal <- getVar =<< expToVar indExp
      case indVal of
        SIntegral ind -> do
          when ((ind >= toInteger (V.length fs) || 0 > ind)) (throw (InvalidWrite "Cannot assign a value outside the allocated space for an array" (unparseExpression ep)))
          setArrayElement pVar elementT fs (fromIntegral ind) srcVal
          return $ Constant $ SBool True
        _ -> throw (TypeError ("array index value (" ++ (T.unpack (renderValueShallow indVal)) ++ ") is not an integer") (unparseExpression ep))
    SMap keyT valueT theMap -> do
      theIndex <- getVar =<< expToVar indExp
      case pVar of
        TypedVariable (SVMType.Mapping _ keyType _ _ _) _ -> void $ enforceUnsignedType keyType theIndex
        _ -> pure ()
      cell <- liftIO $ Variable valueT <$> newIORef srcVal
      let newMap = M.insert theIndex cell theMap
      setVar pVar (SMap keyT valueT newMap)
      return $ Constant $ SBool True
    SBytes bs -> do
      indVal <- getVar =<< expToVar indExp
      case (indVal, srcVal) of
        (SIntegral ind, SIntegral val) -> do
          let ind' = fromIntegral ind
          when ((ind' >= B.length bs || 0 > ind')) (throw (InvalidWrite "Cannot assign a value outside the allocated space for a bytestring" (unparseExpression ep)))
          let (pre', post) = B.splitAt ind' bs
              newVal = SBytes $ B.concat
                [ pre'
                , B.singleton . fromIntegral $ val .&. 0xff
                , maybe "" snd $ B.uncons post
                ]
          setVar pVar newVal
          pure $ Constant srcVal
        (_, SIntegral _) -> throw (TypeError ("bytestring index value (" ++ (T.unpack (renderValueShallow indVal)) ++ ") is not an integer") (unparseExpression ep))
        _ -> throw (TypeError ("bytestring element cannot be set to a non-integer (" ++ (T.unpack (renderValueShallow srcVal)) ++ ")") (unparseExpression ep))
    _ -> do
      -- If it's a mapping, (expToVar dst) IS a reference, so we can set directly to it
      dstVar <- expToVar dst
      setVar dstVar srcVal
      assignmentValue dstVar srcVal
expToVar' ep@(CC.Binary _ "=" (CC.IndexAccess _ _ Nothing) _) = do
  throw (MissingField "index value cannot be empty" (unparseExpression ep))
expToVar' (CC.Binary _ "=" dst src) = do
  srcVal <- getVar =<< expToVar src
  dstVar <- expToVar dst

  setVar dstVar srcVal

  assignmentValue dstVar srcVal
expToVar' x = throw (UnsupportedFeature "expression" (unparseExpression x))

--------------

evaluateAddressMember ::
  MonadSM m =>
  Address ->
  Bool -> -- Is SContract
  SolidString ->
  m Variable
evaluateAddressMember a _ "codehash" = do
  -- Get the chainId for the account
  -- Retreive and resolve the codehash
  codeHash' <- addressStateCodeHash <$> A.lookupWithDefault (A.Proxy @AddressState) a
  case codeHash' of
    SolidVMCode _ ch' -> return (Constant $ SString . keccak256ToHex $ ch')
    cp -> throw (MissingCodeCollection "Address is not a SolidVM contract" (format cp))
--Get the whole code collection when nothing is supplied to the code function
evaluateAddressMember a _ "code" = do
  -- Get the code at the address
  -- Retreive and resolve the codehash
  codeHash' <- addressStateCodeHash <$> A.lookupWithDefault (A.Proxy @AddressState) a
  let ch' = case codeHash' of
        SolidVMCode _ ch1' -> ch1'
        cp -> throw (MissingCodeCollection "Address is not a SolidVM contract" (format cp))
  -- Find the code using the codehash
  cd <- A.lookup (A.Proxy @DBCode) ch'
  let cd' = case cd of
        Just bs -> bs
        Nothing -> throw (MissingCodeCollection "Could not locate SolidVM code collection at address" (format a))
  let decodeCD = DT.decodeUtf8 cd'
  -- Format the result
  return $ Constant $ SString $ T.unpack decodeCD
evaluateAddressMember a _ "nonce" = do
  mAddrSt <- A.lookup (A.Proxy @AddressState) a
  case mAddrSt of
    Just as -> return $ Constant $ SInteger $ addressStateNonce as
    _ -> return $ Constant $ SInteger 0
evaluateAddressMember a _ "balance" = do
  bal <- A.lookup (A.Proxy @AddressState) a
  case bal of
    Just as -> return $ Constant $ SInteger $ addressStateBalance as
    _ -> return $ Constant $ SInteger 0
-- evaluateAddressMember a _ "call" =
evaluateAddressMember a True funcName = return $ Constant $ SContractFunction a funcName
evaluateAddressMember a False itemName = do
  --return $ Constant $ SContractItem addr itemName
  from <- getCurrentAddress
  result <- call' from a CC.DefaultCall itemName [] []
  return . Constant . fromMaybe SNULL $ result

defaultToInt :: Value -> Value
defaultToInt SNULL        = SInteger 0
defaultToInt SReference{} = SInteger 0
defaultToInt x            = x

expToVarAdd :: MonadSM m => CC.Expression -> CC.Expression -> m Variable
expToVarAdd expr1 expr2 = do
  i1' <- arithmeticValue expr1
  i2' <- arithmeticValue expr2
  let addEm i1 i2 = case i1 of
        SIntegral a -> case defaultToInt i2 of
          SIntegral b -> do
            unsigned <- checkUnsignedOperands expr1 i1 expr2 i2
            result <- Operators.integerAdd a b
            pure . Constant $! integerResult unsigned result
          SDecimal b -> do
            Constant . SDecimal <$> Operators.integerDecimalAdd a b
          _ -> throw (TypeError "expToVarAdd" $ format (renderValueShallow i1, renderValueShallow i2))
        SDecimal a -> case defaultToInt i2 of
          SIntegral b -> do
            Constant . SDecimal <$> Operators.decimalIntegerAdd a b
          SDecimal b -> do
            Constant . SDecimal <$> Operators.decimalAdd a b
          _ -> throw (TypeError "expToVarAdd" $ format (renderValueShallow i1, renderValueShallow i2))
        SString a -> case i2 of
          SString b -> do
            Constant . SString <$> Operators.stringAdd a b
          SNULL -> do
            Constant . SString <$> Operators.stringAdd a ""
          SReference{} -> do
            Constant . SString <$> Operators.stringAdd a ""
          _ -> throw (TypeError "expToVarAdd" $ format (renderValueShallow i1, renderValueShallow i2))
        SBytes a -> case i2 of
          SBytes b -> do
            Constant . SBytes <$> Operators.bytesAdd a b
          SNULL -> do
            Constant . SBytes <$> Operators.bytesAdd a B.empty
          SReference{} -> do
            Constant . SBytes <$> Operators.bytesAdd a B.empty
          _ -> throw (TypeError "expToVarAdd" $ format (renderValueShallow i1, renderValueShallow i2))
        SNULL -> case i2 of
          SNULL -> return $ Constant SNULL
          SReference _ -> return $ Constant SNULL
          _ -> addEm i2 i1
        SReference ap1 -> case i2 of
          SReference ap2 -> if ap1 == ap2
                              then pure . Constant $ SReference ap1
                              else pure $ Constant SNULL
          _ -> addEm i2 i1
        _ -> throw (TypeError "expToVarAdd" $ format (renderValueShallow i1, renderValueShallow i2))
  addEm i1' i2'

expToVarArith :: MonadSM m =>
  String ->
  (Integer -> Integer -> m Integer) ->
  (Decimal -> Decimal -> m Decimal) ->
  (Decimal -> Integer -> m Decimal) ->
  (Integer -> Decimal -> m Decimal) ->
  CC.Expression -> CC.Expression -> m Variable
expToVarArith label intOp decOp decIntOp intDecOp expr1 expr2 = do
  i1 <- arithmeticValue expr1
  i2 <- arithmeticValue expr2
  case (defaultToInt i1, defaultToInt i2) of
    (SIntegral a, SIntegral b) -> do
      unsigned <- checkUnsignedOperands expr1 i1 expr2 i2
      result <- intOp a b
      pure . Constant $! integerResult unsigned result
    (SDecimal a, SDecimal b) -> Constant . SDecimal <$> decOp a b
    (SDecimal a, SIntegral b) -> Constant . SDecimal <$> decIntOp a b
    (SIntegral a, SDecimal b) -> Constant . SDecimal <$> intDecOp a b
    _ -> throw (TypeError label $ format (renderValueShallow i1, renderValueShallow i2))

expToVarDivide :: MonadSM m => CC.Expression -> CC.Expression -> m Variable
expToVarDivide = expToVarArith "expToVarDivide" Operators.integerDivide Operators.decimalDivide Operators.decimalIntegerDivide Operators.integerDecimalDivide

expToVarInteger :: MonadSM m => CC.Expression -> (Integer -> Integer -> m Integer) -> CC.Expression -> (Integer -> Value) -> m Variable
expToVarInteger expr1 operation expr2 retType = do
  v1 <- arithmeticValue expr1
  v2 <- arithmeticValue expr2
  i1 <- getIntVal v1
  i2 <- getIntVal v2
  unsigned <- checkUnsignedOperands expr1 v1 expr2 v2
  result <- retType <$> operation i1 i2
  pure . Constant $! case result of
    SIntegral n -> integerResult unsigned n
    value -> value

binopAssign' :: MonadSM m =>
  String ->
  (Integer -> Integer -> m Integer) ->
  (Decimal -> Decimal -> m Decimal) ->
  (Decimal -> Integer -> m Decimal) ->
  (Integer -> Decimal -> m Decimal) ->
  CC.Expression -> CC.Expression -> m Variable
binopAssign' label intOp decOp decIntOp intDecOp lhs rhs = do
  let readVal = arithmeticValue
  delta <- readVal rhs
  curValue <- readVal lhs
  varToAssign <- expToVar lhs
  next <- case (defaultToInt curValue, defaultToInt delta) of
    (SIntegral c, SIntegral d) -> do
      void $ checkUnsignedOperands lhs curValue rhs delta
      SInteger <$> intOp c d
    (SDecimal a, SDecimal b) -> SDecimal <$> decOp a b
    (SDecimal a, SIntegral b) -> SDecimal <$> decIntOp a b
    (SIntegral a, SDecimal b) -> SDecimal <$> intDecOp a b
    _ -> throw (TypeError label $ format (renderValueShallow curValue, renderValueShallow delta))
  setVar varToAssign next
  assignmentValue varToAssign next

binopDivide :: MonadSM m => CC.Expression -> CC.Expression -> m Variable
binopDivide = binopAssign' "binopDivide'" Operators.integerDivideAssign Operators.decimalDivideAssign Operators.decimalIntegerDivideAssign Operators.integerDecimalDivideAssign

addAndAssign :: MonadSM m => CC.Expression -> CC.Expression -> m Variable
addAndAssign lhs rhs = do
  let readVal = arithmeticValue
  delta <- readVal rhs
  curValue <- readVal lhs
  varToAssign <- expToVar lhs
  next <- case (defaultToInt curValue, defaultToInt delta) of
    (SIntegral c, SIntegral d) -> do
      void $ checkUnsignedOperands lhs curValue rhs delta
      SInteger <$> Operators.integerAdd c d
    (SString c, SString d) -> SString <$> Operators.stringAdd c d
    (SBytes c, SBytes d) -> SBytes <$> Operators.bytesAdd c d
    (SDecimal c, SDecimal d) -> SDecimal <$> Operators.decimalAdd c d
    (SDecimal a, SIntegral b) -> SDecimal <$> Operators.decimalIntegerAdd a b
    (SIntegral a, SDecimal b) -> SDecimal <$> Operators.integerDecimalAdd a b
    _ -> throw (TypeError "addAndAssign" $ format (renderValueShallow curValue, renderValueShallow delta))
  setVar varToAssign next
  assignmentValue varToAssign next

binopAssign :: MonadSM m => (Integer -> Integer -> m Integer) -> CC.Expression -> CC.Expression -> m Variable
binopAssign operation lhs rhs = do
  delta <- arithmeticValue rhs
  curValue <- arithmeticValue lhs
  varToAssign <- expToVar lhs
  void $ checkUnsignedOperands lhs curValue rhs delta
  a <- getIntVal curValue
  b <- getIntVal delta
  next <- SInteger <$> operation a b
  setVar varToAssign next
  assignmentValue varToAssign next

-- | Convert a value to an integer. Signedness and bit size are currently ignored;
-- we discourage fixed-size integer types in SolidVM but support this function for
-- backwards compatibility with existing Solidity contracts.
intBuiltin :: MonadSM m => Bool -> Maybe Int -> [Value] -> m Value
intBuiltin _ _ [SEnumVal _ _ enumNum] = intCast (fromIntegral enumNum :: Integer)
intBuiltin _ _ [SIntegral n] = intCast n
intBuiltin _ _ [SDecimal v] = intCast v
intBuiltin _ _ [SString hex] = intCast hex
intBuiltin _ _ [SString hex, SIntegral 16] = intCast (hex, 16 :: Integer)
intBuiltin _ _ [SString dec, SIntegral 10] = intCast (dec, 10 :: Integer)
intBuiltin _ _ [SBytes bs] = intCast bs  -- bytes32 -> uint256 cast
intBuiltin _ _ [SAddress a _] = intCast a  -- address -> int cast
intBuiltin _ _ [SNULL] = intCast ()
intBuiltin _ _ [SReference{}] = intCast ()
intBuiltin signed mSize [] = throw (TypeError (funcName ++ " called with no arguments") "")
  where
    funcName = (if signed then "int" else "uint") ++ maybe "" show mSize
intBuiltin signed mSize (arg:_) = throw (TypeError (funcName ++ " cannot convert " ++ valueTypeName arg) $
  "expected integer, decimal, enum, string, bytes, or address; got " ++ T.unpack (renderValueShallow arg))
  where
    funcName = (if signed then "int" else "uint") ++ maybe "" show mSize

checkedIntBuiltin :: MonadSM m => Bool -> Maybe Int -> [Value] -> m Value
checkedIntBuiltin signed size args = do
  value <- intBuiltin signed size args
  if signed then pure value else pure $! case value of
    SIntegral n -> unsignedInteger n
    _ -> value

-- Preserve the interpreter's existing error categories and messages.
castError :: MonadSM m => (String -> String -> SolidException) -> m a -> m a
castError formatError operation = operation `catch` \err -> case err of
  InvalidArguments message details -> throwIO (formatError message details)
  _ -> throwIO (err :: SolidException)

intCast :: (MonadSM m, GasSize a, Casts.SolidInt a) => a -> m Value
intCast value = castError (\message _ -> TypeError message "") (SInteger <$> MeteredCasts.int value)

decimalCast :: (MonadSM m, GasSize a, Casts.SolidDecimal a) => String -> a -> m Value
decimalCast detail value = castError (\message _ -> TypeError message detail) (SDecimal <$> MeteredCasts.decimal value)

stringCast :: (MonadSM m, GasSize a, Casts.SolidString a) => a -> m Value
stringCast value = castError TypeError (SString . T.unpack <$> MeteredCasts.string value)

addressCast :: (MonadSM m, GasSize a, Casts.SolidAddress a) => a -> m Value
addressCast value = castError TypeError (flip SAddress False <$> MeteredCasts.address value)

boolCast :: (MonadSM m, GasSize a, Casts.SolidBool a) => a -> m Value
boolCast value = castError TypeError (SBool <$> MeteredCasts.bool value)

bytesCast :: (MonadSM m, GasSize a, Casts.SolidBytes a) => a -> m Value
bytesCast value = castError TypeError (SBytes <$> MeteredCasts.bytes value)

decimalBuiltin :: MonadSM m => [Value] -> m Value
decimalBuiltin [SIntegral n] = decimalCast "" n
decimalBuiltin [SString str] = decimalCast str str
decimalBuiltin [SDecimal v] = decimalCast "" v
decimalBuiltin [SNULL] = decimalCast "" ()
decimalBuiltin [SReference{}] = decimalCast "" ()
decimalBuiltin args = throw (TypeError "decimal cast - invalid args" $ format (map renderValueShallow args))

callBuiltinFunction :: MonadSM m => SolidString -> [Value] -> m Value
callBuiltinFunction n args' = do
  let args = case reverse args' of
        SVariadic vs : rest -> reverse rest ++ vs
        _ -> args'
  callBuiltin n =<< traverse (inMemory Nothing) args

cryptoResult :: MonadSM m => [Value] -> m a -> m a
cryptoResult values operation = operation `catch` \err -> case err of
    TypeError message _ | message `elem` ["invalid args passed to poseidon", "invalid args passed to poseidon2"] ->
      throwIO (TypeError message (format (map renderValueShallow values)))
    InvalidArguments message _ | any (`isPrefixOf` message)
      ["bls12381G1Msm: expected", "bls12381G2Msm: expected", "bls12381Pairing: expected", "bls12381HashToCurveG1:", "bls12381HashToCurveG2:"] ->
      throwIO (InvalidArguments message (format (map renderValueShallow values)))
    _ -> throwIO (err :: SolidException)

cryptoInteger :: Value -> Integer
cryptoInteger = either ((throw . TypeError "getIntVal") . T.unpack . renderValueShallow) id . getIntValEither

intsArray :: [Integer] -> Value
intsArray = SArray (SVMType.Int (Just True) Nothing) . V.fromList . map (Constant . SInteger)

poseidonMetered :: MonadSM m => [Value] -> m Value
poseidonMetered xs = cryptoResult xs $ SInteger <$> CryptoBuiltin.poseidon (map cryptoInteger xs)

poseidon2Metered :: MonadSM m => [Value] -> m Value
poseidon2Metered xs = cryptoResult xs $ SInteger <$> CryptoBuiltin.poseidon2 (map cryptoInteger xs)

ecPairingMetered :: MonadSM m => [Integer] -> m Value
ecPairingMetered ints = SBool <$> CryptoBuiltin.ecPairing ints

bls12381G1MsmFromInts :: MonadSM m => [Value] -> m Value
bls12381G1MsmFromInts values = cryptoResult values $ do
  (x, y) <- CryptoBuiltin.bls12381G1MsmInts (map cryptoInteger values)
  pure . STuple . V.fromList $ Constant <$> [SInteger x, SInteger y]

bls12381G2MsmFromInts :: MonadSM m => [Value] -> m Value
bls12381G2MsmFromInts values = cryptoResult values $ do
  ((a, b), (c, d)) <- CryptoBuiltin.bls12381G2MsmInts (map cryptoInteger values)
  pure . STuple . V.fromList $ Constant <$> [SInteger a, SInteger b, SInteger c, SInteger d]

bls12381PairingFromInts :: MonadSM m => [Value] -> m Value
bls12381PairingFromInts values = cryptoResult values $ SBool <$> CryptoBuiltin.bls12381PairingInts (map cryptoInteger values)

poseidon2PermuteMetered :: MonadSM m => B.ByteString -> [Value] -> m Value
poseidon2PermuteMetered params values = intsArray <$> CryptoBuiltin.poseidon2Permute params (map cryptoInteger values)

poseidon2HashMetered :: MonadSM m => B.ByteString -> [Value] -> Integer -> m Value
poseidon2HashMetered params values n = intsArray <$> CryptoBuiltin.poseidon2Hash params (map cryptoInteger values) n

poseidon2HashBytesMetered :: MonadSM m => B.ByteString -> B.ByteString -> Integer -> m Value
poseidon2HashBytesMetered params input n = intsArray <$> CryptoBuiltin.poseidon2HashBytes params input n

poseidon2glValues :: MonadSM m => [Value] -> m Value
poseidon2glValues values = intsArray <$> CryptoBuiltin.poseidon2gl (map cryptoInteger values)

-- | Compile the source of a contract being created. The interpreter type
-- checks it.
compileForCreation :: MonadSM m => String -> m (Keccak256, CC.CodeCollection)
compileForCreation source = do
  -- Because of the current testnet stateroot problem with contracts using an older version of
  -- create/create2 with incomplete codeptrs, this pragma will allow new contract using the
  -- create/create2 features to work correctly but unfortunately, even without the pragma, the contracts
  -- will still work but will have incorrect codeptrs.
  -- Thus, when the testnet wipes, this pragma can largely be removed because the old contracts on the
  -- testnet won't exist anymore and the stateroot mismatches will be fixed.
  isRunningTests <- Env.runningTests <$> getEnv
  opts <- parseOptionsForCurrentBlock
  pair@(hsh, cc) <- codeCollectionFromSourceWith opts isRunningTests True (DT.encodeUtf8 $ T.pack source)
  rejectCodelessImports opts (DT.encodeUtf8 $ T.pack source)
  addNewCodeCollection hsh cc
  pure pair

-- | The create builtins: make a contract from source, at the creator's next
-- address or, given a salt, at the address the salt fixes.
createContract :: MonadSM m => Maybe Value -> String -> String -> ValList -> m Address
createContract salt name source args = do
  Builtin.chargeCreation source
  Builtin.checkCreation salt name source args
  creator <- getCurrentAddress
  (hsh, cc) <- compileForCreation source
  address <- Builtin.creationAddress salt creator hsh name args
  typedHashes <- parseTypedHashes <$> parseOptionsForCurrentBlock
  Builtin.createdAddress <$> create' typedHashes creator address hsh cc (stringToLabel name) args

callBuiltin :: MonadSM m => SolidString -> [Value] -> m Value
callBuiltin "variadic" [SVariadic vs] = SVariadic <$> Builtin.variadic vs
callBuiltin "variadic" vs = SVariadic <$> Builtin.variadic vs
callBuiltin "string" [SString s] = stringCast s
callBuiltin "string" [SAddress a _] = stringCast a
callBuiltin "string" [SIntegral i] = stringCast i
callBuiltin "string" [SIntegral i, SIntegral 10] = stringCast (i, 10 :: Integer)
callBuiltin "string" [SIntegral i, SIntegral 16] = stringCast (i, 16 :: Integer)
callBuiltin "string" [SIntegral i, SIntegral 16, SIntegral bytes] = stringCast (i, 16 :: Integer, bytes)
callBuiltin "string" [SBool b] = stringCast b
callBuiltin "string" [SBytes bs] = stringCast bs
callBuiltin "string" [SBytes bs, SString "utf-8"] =
  castError (\_ _ -> MalformedData "bytestring is not UTF-8 encoded" (format bs))
    (SString . T.unpack <$> MeteredCasts.string (bs, "utf-8" :: String))
callBuiltin "string" [SBytes bs, SString "raw"] = stringCast (bs, "raw" :: String)
callBuiltin "string" [SNULL] = stringCast ()
callBuiltin "string" [SReference{}] = stringCast ()
callBuiltin "string" vs = throw (TypeError "string cast" $ format (map renderValueShallow vs))
callBuiltin "address" [SIntegral a] = addressCast a
callBuiltin "address" [SAddress na b] = (\_ -> SAddress na b) <$> addressCast na
callBuiltin "address" [SContract _ a] = addressCast a
callBuiltin "address" [ss@(SString s)] =
  castError (\_ _ -> TypeError "address cast" (T.unpack (renderValueShallow ss))) (flip SAddress False <$> MeteredCasts.address s)
callBuiltin "address" [SBytes bs] = addressCast bs
callBuiltin "address" [SNULL] = addressCast ()
callBuiltin "address" [SReference{}] = addressCast ()
callBuiltin "address" vs = throw (TypeError "address cast" $ format (map renderValueShallow vs))
callBuiltin ("addmod") [a', b', c'] = do
  (a,b,c) <- (,,) <$> int a' <*> int b' <*> int c'
  SInteger <$> Builtin.addmod a b c
callBuiltin ("mulmod") [a', b', c'] = do
  (a,b,c) <- (,,) <$> int a' <*> int b' <*> int c'
  SInteger <$> Builtin.mulmod a b c
callBuiltin ("blockhash") [bNum] = do
  blockNum <- int bNum
  SString <$> Builtin.blockhash blockNum
callBuiltin ("selfdestruct") [a'] = do
  a <- Metered.invoke (valueSize a') (getAddressVal a')
  SBool <$> Builtin.selfdestruct a
callBuiltin "account" vs = throw (TypeError "account cast" $ format (map renderValueShallow vs))
callBuiltin "bool" [SBool b] = boolCast b
callBuiltin "bool" [v@(SString str)] =
  castError (\_ _ -> TypeError "bool cast" (format (map renderValueShallow [v]))) (SBool <$> MeteredCasts.bool str)
callBuiltin "bool" [SNULL] = boolCast ()
callBuiltin "bool" [SReference _] = boolCast ()
callBuiltin "bool" vs = throw (TypeError "bool cast" $ format (map renderValueShallow vs))
callBuiltin "byte" [SIntegral n] = SInteger <$> Builtin.byte n
callBuiltin "byte" [SNULL] = SInteger <$> Builtin.byte 0
callBuiltin "byte" [SReference _] = SInteger <$> Builtin.byte 0
callBuiltin "byte" vs = throw (TypeError "byte cast" $ format (map renderValueShallow vs))
callBuiltin "bytes" [SIntegral i] = bytesCast i
callBuiltin "bytes" [SString s] = bytesCast s
callBuiltin "bytes" [SBytes bs] = bytesCast bs
callBuiltin "bytes" [SString s, SString "utf-8"] = bytesCast s
callBuiltin "bytes" [SString s, SString "raw"] = bytesCast (s, "raw" :: String)
callBuiltin "bytes" [SAddress a _] = bytesCast a
callBuiltin "bytes" [SNULL] = bytesCast ()
callBuiltin "bytes" [SReference _] = bytesCast ()
callBuiltin "uint" args = checkedIntBuiltin False Nothing args
callBuiltin "int" args = checkedIntBuiltin True Nothing args
-- Handle sized integer type casts (uint256, uint128, uint120, int256, etc.)
callBuiltin name args
  | "uint" `T.isPrefixOf` name && T.all isDigit (T.drop 4 name) = checkedIntBuiltin False (Just $ read $ T.unpack $ T.drop 4 name) args
  | "int" `T.isPrefixOf` name && T.all isDigit (T.drop 3 name) = checkedIntBuiltin True (Just $ read $ T.unpack $ T.drop 3 name) args
-- Handle sized bytes type casts (bytes1, bytes2, ..., bytes32)
-- bytes32(integer) - convert to bytes representation, padded to correct size
callBuiltin name [arg]
  | "bytes" `T.isPrefixOf` name && not (T.null (T.drop 5 name)) && T.all isDigit (T.drop 5 name) =
      let mSize = readMaybe (T.unpack $ T.drop 5 name) :: Maybe Int
       in case arg of
            SIntegral i ->
              let size = fromMaybe 32 mSize
              in bytesCast (size, i)
            SString s -> bytesCast (mSize, s)
            SBytes s -> bytesCast (mSize, s)
            _ -> throw (InvalidArguments ("Could not convert to " ++ labelToString name) (T.unpack (renderValueShallow arg)))
callBuiltin "decimal" args = decimalBuiltin args
callBuiltin "identity" [v] = Builtin.identity v
callBuiltin "__solidvm_b16encode" [SBytes input] =
  SBytes <$> Builtin.b16encode input
callBuiltin "__solidvm_b16encode" args = throw (TypeError "b16encode" $ format (map renderValueShallow args))
callBuiltin "__solidvm_b16decode" [SBytes input] =
  SBytes <$> Builtin.b16decode input
callBuiltin "__solidvm_b16decode" args = throw (TypeError "b16decode" $ format (map renderValueShallow args))
callBuiltin "__solidvm_normalizeHex" [SString input] =
  SString <$> Builtin.normalizeHex input
callBuiltin "__solidvm_normalizeHex" args = throw (TypeError "normalizeHex" $ format (map renderValueShallow args))
callBuiltin "log" args = SNULL <$ Builtin.logValues (showSM <=< forceValue) args
callBuiltin "keccak256" [SBytes bs] = SBytes <$> Builtin.keccak256 bs
callBuiltin "keccak256" args = do
  typed <- getCurrentCodeAddress >>= usesTypedHashes
  if typed then case args of
    [SString s] -> SBytes <$> Builtin.keccak256 (DT.encodeUtf8 $ T.pack s)
    _ -> throw (TypeError "keccak256 expects one bytes argument" "keccak256")
  else SString <$> (Builtin.hashHex PureHashing.keccak256 . rlpEncodeValues =<< rlpForkValues args)
callBuiltin "keccak256RLP" args = SBytes <$> (Builtin.keccak256RLP . rlpEncodeValues =<< rlpForkValues args)
callBuiltin "ecrecover" [h', v', r', s'] = do
    bytestringHash <- getBytesVal h'
    v <- int v'
    rIntHash <- Metered.invoke (valueSize r') $ case r' of
      SIntegral r -> pure r
      SString r -> castError (\_ _ -> InvalidArguments "parseHex: error parsing r: " r) (Casts.int (r, 16 :: Integer))
      _ -> throw (InvalidArguments "ecrecover: r must be a hex string or an integer" (T.unpack (renderValueShallow r')))
    sIntHash <- Metered.invoke (valueSize s') $ case s' of
      SIntegral s -> pure s
      SString s -> castError (\_ _ -> InvalidArguments "parseHex: error parsing s: " s) (Casts.int (s, 16 :: Integer))
      _ -> throw (InvalidArguments "ecrecover: s must be a hex string or an integer" (T.unpack (renderValueShallow s')))
    flip SAddress False <$> Builtin.ecrecover bytestringHash v rIntHash sIntHash
callBuiltin "verifyP256" (h' : r' : s' : p') = do
  h <- getBytesVal h'
  SBool <$> Builtin.verifyP256 h publicKey ((,) <$> int r' <*> int s')
  where
    publicKey = case p' of
      [x', y'] -> Left <$> ((,) <$> int x' <*> int y')
      [pub'] -> Right <$> case pub' of
        SBytes bs -> pure bs
        SString s -> pure $ PureSignatures.p256PublicKeyFromHex s
        _ -> throw (InvalidArguments "Could not decode public key: invalid value" (T.unpack (renderValueShallow pub')))
      _ -> throw (InvalidArguments "Invalid arguments for P-256 public key" (format (map renderValueShallow p')))
callBuiltin "sha256" [SBytes bs] = SBytes <$> Builtin.sha256 bs
callBuiltin "sha256" args = SString <$> (Builtin.hashHex PureHashing.sha256 . rlpEncodeValues =<< rlpForkValues args)
callBuiltin "ripemd160" [SBytes bs] = SBytes <$> Builtin.ripemd160 bs
callBuiltin "ripemd160" args = SString <$> (Builtin.hashHex PureHashing.ripemd160 . rlpEncodeValues =<< rlpForkValues args)
callBuiltin "base64encode" [SBytes bs] = SBytes <$> Builtin.base64encode bs
callBuiltin "base64encode" [SString s] = SString <$> Builtin.base64String PureHashing.base64encode s
callBuiltin "base64urlencode" [SBytes bs] = SBytes <$> Builtin.base64urlencode bs
callBuiltin "base64urlencode" [SString s] = SString <$> Builtin.base64String PureHashing.base64urlencode s
callBuiltin "modExp" [b, e, m] = SIntegral <$> CryptoBuiltin.modExp (cryptoInteger b) (cryptoInteger e) (cryptoInteger m)
callBuiltin "ecAdd" [a, b, c, d] = do
  (x, y) <- CryptoBuiltin.ecAdd (cryptoInteger a) (cryptoInteger b) (cryptoInteger c) (cryptoInteger d)
  pure . STuple . V.fromList $ Constant <$> [SUnsigned x, SUnsigned y]
callBuiltin "ecMul" [a, b, c] = do
  (x, y) <- CryptoBuiltin.ecMul (cryptoInteger a) (cryptoInteger b) (cryptoInteger c)
  pure . STuple . V.fromList $ Constant <$> [SUnsigned x, SUnsigned y]
callBuiltin "ecPairing" [SVariadic xs] = ecPairingMetered =<< traverse int xs
callBuiltin "ecPairing" [SArray _ xs] = ecPairingMetered =<< traverse getInt (V.toList xs)
callBuiltin "ecPairing" xs = ecPairingMetered =<< traverse int xs
callBuiltin "bls12381G1Add" [SBytes b] = SBytes <$> CryptoBuiltin.bls12381G1Add b
callBuiltin "bls12381G1Add" [a, b, c, d] = do
  (x, y) <- CryptoBuiltin.bls12381G1AddInts (cryptoInteger a) (cryptoInteger b) (cryptoInteger c) (cryptoInteger d)
  pure . STuple . V.fromList $ Constant <$> [SInteger x, SInteger y]
callBuiltin "bls12381G1Msm" [SBytes b] = SBytes <$> CryptoBuiltin.bls12381G1Msm b
callBuiltin "bls12381G1Msm" [SVariadic xs] = bls12381G1MsmFromInts xs
callBuiltin "bls12381G1Msm" [SArray _ xs] = bls12381G1MsmFromInts =<< traverse weakGetVar (V.toList xs)
callBuiltin "bls12381G1Msm" xs = bls12381G1MsmFromInts xs
callBuiltin "bls12381G2Add" [SBytes b] = SBytes <$> CryptoBuiltin.bls12381G2Add b
callBuiltin "bls12381G2Add" [a, b, c, d, e, f, g, h] = do
  ((x, y), (z, w)) <- CryptoBuiltin.bls12381G2AddInts
    (cryptoInteger a) (cryptoInteger b) (cryptoInteger c) (cryptoInteger d)
    (cryptoInteger e) (cryptoInteger f) (cryptoInteger g) (cryptoInteger h)
  pure . STuple . V.fromList $ Constant <$> [SInteger x, SInteger y, SInteger z, SInteger w]
callBuiltin "bls12381G2Msm" [SBytes b] = SBytes <$> CryptoBuiltin.bls12381G2Msm b
callBuiltin "bls12381G2Msm" [SVariadic xs] = bls12381G2MsmFromInts xs
callBuiltin "bls12381G2Msm" [SArray _ xs] = bls12381G2MsmFromInts =<< traverse weakGetVar (V.toList xs)
callBuiltin "bls12381G2Msm" xs = bls12381G2MsmFromInts xs
callBuiltin "bls12381Pairing" [SBytes b] = SBool <$> CryptoBuiltin.bls12381Pairing b
callBuiltin "bls12381Pairing" [SVariadic xs] = bls12381PairingFromInts xs
callBuiltin "bls12381Pairing" [SArray _ xs] = bls12381PairingFromInts =<< traverse weakGetVar (V.toList xs)
callBuiltin "bls12381Pairing" xs = bls12381PairingFromInts xs
callBuiltin "bls12381MapFpToG1" [SBytes b] = SBytes <$> CryptoBuiltin.mapFpToG1 b
callBuiltin "bls12381MapFp2ToG2" [SBytes b] = SBytes <$> CryptoBuiltin.mapFp2ToG2 b
callBuiltin "bls12381HashToCurveG1" [SBytes msg, SBytes dst] = cryptoResult [SBytes msg, SBytes dst] $ SBytes <$> CryptoBuiltin.hashToCurveG1 msg dst
callBuiltin "bls12381HashToCurveG2" [SBytes msg, SBytes dst] = cryptoResult [SBytes msg, SBytes dst] $ SBytes <$> CryptoBuiltin.hashToCurveG2 msg dst
callBuiltin "bls12381DecompressG1" [SBytes b] = SBytes <$> CryptoBuiltin.decompressG1 b
callBuiltin "bls12381DecompressG2" [SBytes b] = SBytes <$> CryptoBuiltin.decompressG2 b
callBuiltin "poseidon" [SVariadic xs] = poseidonMetered xs
callBuiltin "poseidon" [SArray _ xs] = poseidonMetered =<< traverse weakGetVar (V.toList xs)
callBuiltin "poseidon" xs = poseidonMetered xs
callBuiltin "poseidon2" [SVariadic xs] = poseidon2Metered xs
callBuiltin "poseidon2" [SArray _ xs] = poseidon2Metered =<< traverse weakGetVar (V.toList xs)
callBuiltin "poseidon2" xs = poseidon2Metered xs
callBuiltin "poseidon2Compress" [a, b] = SInteger <$> CryptoBuiltin.poseidon2Compress (cryptoInteger a) (cryptoInteger b)
-- Parametrized Poseidon2 (see Builtins.P2Instance): params select a
-- registered instance; results come back as a uint256[] of canonical elements.
callBuiltin "poseidon2Permute" [SBytes p, SArray _ xs] = poseidon2PermuteMetered p =<< traverse weakGetVar (V.toList xs)
callBuiltin "poseidon2Permute" [SBytes p, SVariadic xs] = poseidon2PermuteMetered p xs
callBuiltin "poseidon2Permute" (SBytes p : xs) = poseidon2PermuteMetered p xs
callBuiltin "poseidon2Hash" [SBytes p, SArray _ xs, n] = do
  ins <- traverse weakGetVar (V.toList xs)
  poseidon2HashMetered p ins =<< int n
callBuiltin "poseidon2Hash" [SBytes p, SVariadic xs, n] = poseidon2HashMetered p xs =<< int n
callBuiltin "poseidon2HashBytes" [SBytes p, SBytes d, n] = poseidon2HashBytesMetered p d =<< int n
callBuiltin "poseidon2gl" [SArray _ xs] = do
  ins <- traverse weakGetVar (V.toList xs)
  poseidon2glValues ins
callBuiltin "poseidon2gl" [SVariadic xs] = poseidon2glValues xs
callBuiltin "poseidon2gl" xs = poseidon2glValues xs
callBuiltin "poseidon2glBytes" [SBytes d] = intsArray <$> CryptoBuiltin.poseidon2glBytes d
callBuiltin ("payable") [a] = (fmap (uncurry SAddress) . Builtin.payable) =<< getAddressVal a
callBuiltin "require" (condVar : msg) = do
  cond <- getBoolVal condVar
  case msg of
    [] -> Builtin.require cond Nothing
    (SString s : _) -> Builtin.require cond (Just s)
    (m : _) -> Builtin.require cond (Just $ T.unpack (renderValueShallow m))
  return SNULL
callBuiltin "assert" [cond] = pure . const SNULL =<< Builtin.assert =<< getBoolVal cond

callBuiltin "create" (cName : src : argVals) = do
  (contractName', contractSrc) <- (,) <$> getStringVal cName <*> getStringVal src
  flip SAddress False <$> createContract Nothing contractName' contractSrc argVals
callBuiltin "create2" (salt : n : src : argVals) = do
  (contractName', contractSrc) <- (,) <$> getStringVal n <*> getStringVal src
  flip SAddress False <$> createContract (Just salt) contractName' contractSrc argVals
callBuiltin "setBlockContext" [proposer', prevProposer', prevIntended', prevRound'] = do
  proposer <- getAddressVal proposer'
  prevProposer <- getAddressVal prevProposer'
  prevIntended <- getAddressVal prevIntended'
  prevRound <- int prevRound'
  SNULL <$ Builtin.setBlockContext proposer prevProposer prevIntended prevRound
callBuiltin "fastForward" (secs : mBlocks) = do
  seconds <- int secs
  blocks <- case mBlocks of
    [] -> pure 1
    (blks : _) -> int blks
  SNULL <$ Builtin.fastForward seconds blocks

callBuiltin "abiEncode" args = SBytes <$> Builtins.abiEncode args
callBuiltin "abiEncodePacked" args = SBytes <$> Builtins.abiEncodePacked args
callBuiltin "abiDecode" (SBytes bs : typeArgs) = abiDecode bs typeArgs
callBuiltin "abiDecode" args = throw (InvalidArguments "abi.decode expects (bytes, types...)" (format (map renderValueShallow args)))

callBuiltin x args = throw (UnknownFunction (formatBuiltinError (labelToString x) args) (labelToString x))

-- Format a helpful error message for builtin function calls
formatBuiltinError :: String -> [Value] -> String
formatBuiltinError funcName args =
  "no matching overload for '" ++ funcName ++ "'\n" ++
  "  received: (" ++ intercalate ", " (map valueTypeName args) ++ ")\n" ++
  "  arguments:\n" ++ unlines (zipWith showArg [1..] args) ++
  "  hint: builtin functions expect concrete values, not References"
  where
    showArg :: Int -> Value -> String
    showArg n v = "    " ++ show n ++ ": " ++ format v

-- Format argument mismatch error message (uses showType from Typechecker)
formatArgMismatch :: [(Value, SVMType.Type)] -> String
formatArgMismatch pairs =
  unlines $ zipWith formatOne [1..] pairs
  where
    formatOne :: Int -> (Value, SVMType.Type) -> String
    formatOne n (val, expectedType) =
      "  Argument " ++ show n ++ ": got " ++ valueTypeName val ++ ", expected " ++ T.unpack (showType expectedType)

runTheConstructors :: MonadSM m => Address -> Address -> Keccak256 -> CC.CodeCollection -> SolidString -> ValList -> m ()
runTheConstructors from to hsh cc contractName' argVals' = do
  let !contract' =
        fromMaybe (throw (MissingType "contract inherits from nonexistent parent" (labelToString contractName'))) $
          cc ^. CC.contracts . at contractName'
      argPairs = fromMaybe [] . fmap CC._funcArgs $ contract' ^. CC.constructor
      argTypeNames =
        map fst $
          sortWith snd $
            [ ((t, n), i)
              | (n, CC.IndexedType {CC.indexedTypeType = t, CC.indexedTypeIndex = i}) <- argPairs
            ]
  onTraced $
    liftIO $
      putStrLn $
        box
          ["running constructor: " ++ labelToString contractName' ++ "(" ++ intercalate ", " (map (maybe "" labelToString . snd) argTypeNames) ++ ")"]

  argVals <- case contract' ^. CC.constructor of
    Nothing -> pure argVals'
    Just theConstructor -> validateFunctionArguments cc contract' "<constructor>" [] theConstructor argVals' >>= \case
      Just (_, vals) -> pure vals
      Nothing -> throw (InvalidArguments "constructor arguments don't match" (format (contractName', map renderValueShallow argVals')))

  Metered.functionEntry (ValueArguments argVals)

  zipped <- do
        let go [(SVMType.Variadic, n)] [SVariadic vs'] = do
              var <- typedVariable SVMType.Variadic (Constant $ SVariadic vs')
              pure [(n, (SVMType.Variadic, var))]
            go [(SVMType.Variadic, n)] vs' = do
              var <- typedVariable SVMType.Variadic (Constant $ SVariadic vs')
              pure [(n, (SVMType.Variadic, var))]
            go [] _ = pure []
            go _ [] = pure []
            go ((t,n):tns) (v:vs') = do
              correctedVal <- coerceDeclaredValue contract' cc t v
              var <- createVar correctedVal >>= typedVariable t
              ((n,(t,var)):) <$> go tns vs'
        map (fmap snd) <$> go argTypeNames argVals

  void . withCallInfo to to contract' "constructor" hsh cc (M.fromList [(n, v) | (Just n, v) <- zipped, n /= ""]) False False . pushSender from $ do
    setCallArguments (map snd zipped)

    forM_ [(n, e) | (n, CC.VariableDecl _ _ (Just e) _ _) <- M.toList $ contract' ^. CC.storageDefs] $ \(n, e) -> do
      v <- expToVar e
      setVar (Constant (SReference (MS.StoragePath [MS.Field $ BC.pack $ labelToString n]))) =<< getVar v

    forM_ [(n, theType) | (n, CC.VariableDecl theType _ Nothing _ _) <- M.toList $ contract' ^. CC.storageDefs] $ \(n, theType) -> do
      case theType of
        SVMType.Mapping _ _ _ _ _ -> return ()
        SVMType.Array _ _ -> return ()
        t -> do
          defVal <- createDefaultValueWith (decrementGas 1) cc contract' t
          currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
          for_ (toBasic currentBlockNum defVal) $ markDiffForAction to (MS.StoragePath [MS.Field $ BC.pack $ labelToString n])
    -- SVMType.Bool -> markDiffForAction to (MS.StoragePath [MS.Field $ BC.pack $ labelToString n]) $ MS.BBool False

    forM_ (reverse $ contract' ^. CC.parents) $ \parent -> do
      -- Get explicit constructor args if present, otherwise use empty args for parameterless constructors
      let maybeArgs = M.lookup parent . CC._funcConstructorCalls =<< contract' ^. CC.constructor
      case maybeArgs of
        Just args'' -> do
          vals <- traverse (getVar <=< expToVar) args''
          runTheConstructors from to hsh cc parent vals
        Nothing -> do
          -- Only call parent constructor with empty args if it has no parameters
          -- (If parent constructor requires args and child doesn't provide them,
          -- the child is using an initializer pattern - don't auto-call)
          let parentContract = cc ^. CC.contracts . at parent
              parentConstructorArgs = fromMaybe [] . fmap CC._funcArgs . (>>= (^. CC.constructor)) $ parentContract
          when (null parentConstructorArgs) $
            runTheConstructors from to hsh cc parent []

    case contract' ^. CC.constructor of
      Just theFunction -> do
        let theModifierNames = map fst $ (CC._funcModifiers theFunction)
        !theModifiers' <- forM theModifierNames $ \name -> do
          case M.lookup name (contract' ^. CC.modifiers) of
            Just theModifier -> do
              return $ Just theModifier
            Nothing -> do
              if name `elem` contract' ^. CC.parents then return Nothing else throw (MissingField "modifier not found" (labelToString name))
        let theModifiers = catMaybes theModifiers'
        !commands <- case CC._funcContents theFunction of
          Nothing -> throw (MissingField "contract constructor has been declared but not defined" (labelToString contractName'))
          Just cms -> pure cms
        -- let modifierArgs = map CC.modifierArgs theModifiers
        let !modContentsList = map (\m -> fromMaybe (throw (MissingField "Function call: Modifier has been declared but not defined" (show $ CC._modifierContext m))) (CC._modifierContents m)) theModifiers
        _ <- runModifiersAndStatements (map ([],) modContentsList) (runStatementBlock commands)
        pure ()
      Nothing -> return ()
    addDelegatecall to hsh $ labelToText contractName'

  return ()

-- | How a storage reference handed to another contract was read before
-- 'storageCopyForkActive'. Kept only so that blocks before the fork replay as
-- they ran.
resolveArgRefBeforeCopyRules :: MonadSM m => Address -> CC.Contract -> CC.CodeCollection -> SVMType.Type -> Value -> m Value
resolveArgRefBeforeCopyRules src contract cc argType arg = case arg of
  SReference r -> do
    stored <- getStorageValue src r
    case stored of
      SReference _ -> case argType of
        SVMType.Array t' _ -> do
          lenVal <- resolveArgRef src contract cc (SVMType.Int Nothing Nothing) (SReference $ r `MS.snoc` MS.Field "length")
          case lenVal of
            SIntegral l' -> do
              elems <- for [0 .. l' - 1] $ \i ->
                resolveArgRef src contract cc t' (SReference $ r `MS.snoc` MS.Index (BC.pack $ show i))
              vars <- traverse createVar elems
              pure . SArray t' $ V.fromList vars
            _ -> pure $ SArray t' V.empty
        SVMType.Struct _ s -> do
          case (M.lookup s $ contract ^. CC.structs) <|> (M.lookup s $ cc ^. CC.flStructs) of
            Just defs -> do
              fieldPairs <- for defs $ \(field, t', _) -> do
                fv <- resolveArgRef src contract cc (CC.fieldTypeType t') (SReference $ r `MS.snoc` MS.Field (BC.pack $ labelToString field))
                var <- createVar fv
                pure (field, var)
              pure . SStruct s $ M.fromList fieldPairs
            Nothing -> pure arg
        SVMType.UnknownLabel s -> do
          case (M.lookup s $ contract ^. CC.structs) <|> (M.lookup s $ cc ^. CC.flStructs) of
            Just defs -> do
              fieldPairs <- for defs $ \(field, t', _) -> do
                fv <- resolveArgRef src contract cc (CC.fieldTypeType t') (SReference $ r `MS.snoc` MS.Field (BC.pack $ labelToString field))
                var <- createVar fv
                pure (field, var)
              pure . SStruct s $ M.fromList fieldPairs
            Nothing -> pure arg
        _ -> createDefaultValueWith (decrementGas 1) cc contract argType
      v' -> pure v'
  _ -> pure arg

-- | Which types were taken for arrays, structs and mappings before
-- 'storageCopyForkActive': a struct named with its contract was not.
referenceTypeBeforeCopyRules :: CC.CodeCollection -> CC.Contract -> SVMType.Type -> Bool
referenceTypeBeforeCopyRules cc contract = \case
  SVMType.Array {} -> True
  SVMType.Mapping {} -> True
  SVMType.Struct {} -> True
  SVMType.Variadic -> True
  SVMType.UnknownLabel s -> isJust $ (M.lookup s $ contract ^. CC.structs) <|> (M.lookup s $ cc ^. CC.flStructs)
  _ -> False

-- | Materialize an incoming `SReference` argument by loading its array/struct contents
-- from the *source* address's storage. This is needed when an external call or a contract
-- creation passes a storage reference from the caller — the callee can't read the caller's
-- storage, so we snapshot the value into a concrete `SArray`/`SStruct` here.
resolveArgRef ::
  MonadSM m =>
  Address ->
  CC.Contract ->
  CC.CodeCollection ->
  SVMType.Type ->
  Value ->
  m Value
resolveArgRef src contract cc argType arg = case arg of
  SReference r -> storageCopyForkActive >>= \case
    False -> resolveArgRefBeforeCopyRules src contract cc argType arg
    True -> do
      -- The place is laid out as the contract it belongs to declares it: the
      -- running contract when the place is its own, and otherwise the one
      -- given. What the other side declares under the same name is not asked.
      running <- getCurrentCallInfoIfExists
      let owners = [(currentContract frame, codeCollection frame) | Just frame <- [running], currentAddress frame == src] ++ [(contract, cc)]
      case [(owner, ownerCC, t) | (owner, ownerCC) <- owners, Just t <- [declaredType ownerCC owner r]] of
        (owner, ownerCC, t) : _ -> fromStorage src ownerCC owner t r
        [] -> fromStorage src cc contract argType r
  SArray elementT vs ->
    let t' = case argType of
               SVMType.Array t'' _ -> t''
               _ -> argType
     in SArray elementT <$> traverse (fmap Constant . resolveArgRef src contract cc t' <=< weakGetVar) vs
  SMap keyT valueT m ->
    let t' = case argType of
               SVMType.Mapping _ _ t'' _ _ -> t''
               _ -> argType
     in SMap keyT valueT <$> traverse (fmap Constant . resolveArgRef src contract cc t' <=< weakGetVar) m
  SStruct n vs -> SStruct n <$> traverse (fmap Constant . resolveArgRef src contract cc argType <=< weakGetVar) vs
  SVariadic vs -> argReferenceForkActive >>= \case
    True -> SVariadic <$> traverse (resolveArgRef src contract cc argType) vs
    False -> pure arg
  _ -> pure arg

resolveArgRefs ::
  MonadSM m =>
  Address ->
  CC.Contract ->
  CC.CodeCollection ->
  [(Maybe SolidString, CC.IndexedType)] ->
  ValList ->
  m ValList
resolveArgRefs src contract cc argDefs args =
  let go ts'@[(_, CC.IndexedType _ t@SVMType.Variadic _)] (v : vs') = (:) <$> resolveArgRef src contract cc t v <*> go ts' vs'
      go ((_, CC.IndexedType _ t _) : ts') (v : vs') = (:) <$> resolveArgRef src contract cc t v <*> go ts' vs'
      go _ vs' = pure vs'
   in mapM_ chargeNested args >> go argDefs args

-- Note: this is intentionally nonstrict in `theType`
addLocalVariable :: MonadSM m => SolidString -> Value -> m ()
addLocalVariable name value = do
  Metered.localWrite
  --  initializeStorage (AddressedPath (Left LocalVar) . MS.singleton $ BC.pack name) value
  newVariable <- liftIO . fmap (Variable (typeOfValue value)) . newIORef =<< memoryValue value
  addLocalBinding name newVariable

addLocalBinding :: MonadSM m => SolidString -> Variable -> m ()
addLocalBinding name newVariable = unless (name == "") $ do
  cs <- Mod.get (Mod.Proxy @[CallInfo])
  case cs of
    [] -> throw (InternalError ("addLocalVariable called with an empty stack: " ++ format (name, newVariable)))
    (currentSlice : rest) -> do
      let lvs NE.:| lvs' = localVariables currentSlice
      Mod.put (Mod.Proxy @[CallInfo]) $
        currentSlice
          { localVariables =
              M.insert name newVariable lvs
                NE.:| lvs'
          } :
        rest

-- | Replace the innermost scope of local variables.
setLocalScope :: MonadSM m => M.Map SolidString Variable -> m ()
setLocalScope scope = Mod.modify_ (Mod.Proxy @[CallInfo]) $ \case
  [] -> throw (InternalError "setLocalScope was called with an empty stack")
  (frame : rest) ->
    let _ NE.:| outer = localVariables frame
     in pure $ frame {localVariables = scope NE.:| outer} : rest

addTypedLocalVariable :: MonadSM m => SVMType.Type -> SolidString -> Value -> m ()
addTypedLocalVariable typ name value = do
  Metered.localWrite
  checked <- memoryValue =<< enforceUnsignedType typ value
  var <- liftIO $ fmap (Variable typ) $ newIORef checked
  typed <- typedVariable typ var
  addLocalBinding name typed

-- A callee can declare the same error with different argument types. A handler
-- may ignore or overwrite an incompatible argument before reading it.
addCatchArgument :: MonadSM m => SVMType.Type -> SolidString -> Maybe MS.BasicValue -> m ()
addCatchArgument typ name Nothing = do
  -- A missing argument shadows outer names but incurs no write.
  ref <- liftIO $ newIORef (SInvalidCatchArgument name)
  addLocalBinding name (TypedVariable typ (Variable typ ref))
addCatchArgument typ name (Just arg) = do
  contract <- getCurrentContract
  (_, cc) <- getCurrentCodeCollection
  let decode t = case (t, arg) of
        (SVMType.UserDefined _ actual, _) -> decode actual
        (_, MS.BDefault) -> defaultValue contract t
        (SVMType.Int{}, MS.BInteger _) -> fromBasic arg
        (SVMType.Int (Just False) _, _) -> throw (TypeError "expected unsigned integer" (show arg))
        (SVMType.Decimal, MS.BInteger n) -> SDecimal (fromInteger n)
        (SVMType.Decimal, MS.BDecimal _) -> fromBasic arg
        (SVMType.Bool, MS.BBool _) -> fromBasic arg
        (SVMType.String{}, MS.BString _) -> fromBasic arg
        (SVMType.Bytes{}, MS.BString s) -> SBytes s
        (SVMType.Bytes{}, MS.BBytes _) -> fromBasic arg
        (SVMType.Address payable, MS.BAddress a) -> SAddress a payable
        (SVMType.Address payable, MS.BContract _ a) -> SAddress a payable
        (SVMType.UnknownLabel n, _) | Just members <- enumMembers cc contract t -> decode (SVMType.Enum Nothing n (Just members))
        (SVMType.UnknownLabel n, _) | M.member n (cc ^. CC.contracts) -> decode (SVMType.Contract n)
        (SVMType.Contract n, MS.BAddress a) -> SContract n a
        (SVMType.Contract n, MS.BContract _ a) -> SContract n a
        (SVMType.Enum{}, MS.BEnumVal{}) -> fromBasic arg
        (SVMType.Enum{}, MS.BInteger n) -> SInteger n
        _ -> SInvalidCatchArgument name
  addTypedLocalVariable typ name (decode typ)

evaluateConstant :: MonadSM m => CC.Contract -> CC.CodeCollection -> CC.ConstantDecl -> m Variable
evaluateConstant contract cc declaration = do
  var <- expToVar (declaration ^. CC.constInitialVal)
  value <- getVar var
  Constant <$> coerceUnsignedValue contract cc (declaration ^. CC.constType) value

coerceDeclaredValue :: MonadSM m => CC.Contract -> CC.CodeCollection -> SVMType.Type -> Value -> m Value
coerceDeclaredValue contract cc typ value = do
  let corrected = coerceType contract cc typ value
  coerceUnsignedValue contract cc typ corrected

runTheCall ::
  MonadSM m =>
  Address ->
  Address ->
  CC.Contract ->
  SolidString ->
  Keccak256 ->
  CC.CodeCollection ->
  CC.Func ->
  ValList ->
  Bool ->
  Bool ->
  m ([(Maybe SolidString, CC.IndexedType)], Maybe Value)
runTheCall addr cAddr cont fName h coll func vals r f = (func ^. CC.funcVals,) <$>
  runTheCallWithVars addr cAddr cont fName h coll func vals [] (NeedsValidation []) r f

runTheCallValidated ::
  MonadSM m =>
  CallValidation ->
  Address ->
  Address ->
  CC.Contract ->
  SolidString ->
  Keccak256 ->
  CC.CodeCollection ->
  CC.Func ->
  ValList ->
  Bool ->
  Bool ->
  m ([(Maybe SolidString, CC.IndexedType)], Maybe Value)
runTheCallValidated validation addr cAddr cont fName h coll func vals r f = (func ^. CC.funcVals,) <$>
  runTheCallWithVars addr cAddr cont fName h coll func vals [] validation r f

data CallValidation = NeedsValidation CC.ArgList | AlreadyValidated

validatedCallMode :: CC.Func -> ValList -> CallValidation
validatedCallMode original vals
  | null (CC._funcOverload original) && not (any isReference vals) = AlreadyValidated
  | otherwise = NeedsValidation []
  where
    isReference SReference{} = True
    isReference _ = False

{-# NOINLINE astIntrinsicsEnabled #-}
astIntrinsicsEnabled :: Bool
astIntrinsicsEnabled = unsafePerformIO $ (== Just "1") <$> lookupEnv "SOLIDVM_AST_INTRINSICS"

-- Mirrors FastUIntIR's compileCanonicalNormalizeHex / compileCanonicalBytesHex:
-- contract name, function name, signature and statement shape must all match.
canonicalHostBuiltin :: CC.Contract -> SolidString -> CC.Func -> Maybe SolidString
canonicalHostBuiltin contract' funcName theFunction
  | not (null (CC._funcModifiers theFunction)) = Nothing
  | otherwise = case (labelToString (contract' ^. CC.contractName), labelToString funcName) of
      ("StringUtils", "normalizeHex") ->
        case (CC._funcArgs theFunction, CC._funcVals theFunction, CC._funcContents theFunction) of
          ( [(Just "s", CC.IndexedType _ SVMType.String {} _)],
            [(Nothing, CC.IndexedType _ SVMType.String {} _)],
            Just
              [ CC.SimpleStatement (CC.VariableDefinition [CC.VarDefEntry _ _ "hexPart" _] (Just _)) _,
                CC.Return (Just _) _
                ]
            ) -> Just "__solidvm_normalizeHex"
          _ -> Nothing
      ("BytesUtils", "b16encode") -> bytesBody $ \case
        [ CC.SimpleStatement (CC.VariableDefinition [CC.VarDefEntry _ _ "dst" _] (Just _)) _,
          CC.ForStatement {},
          CC.Return (Just (CC.Variable _ "dst")) _
          ] -> Just "__solidvm_b16encode"
        _ -> Nothing
      ("BytesUtils", "b16decode") -> bytesBody $ \case
        [ CC.SimpleStatement (CC.VariableDefinition [CC.VarDefEntry _ _ "isEven" _] (Just _)) _,
          CC.SimpleStatement (CC.VariableDefinition [CC.VarDefEntry _ _ "offset" _] (Just _)) _,
          CC.SimpleStatement (CC.VariableDefinition [CC.VarDefEntry _ _ "dst" _] (Just _)) _,
          CC.IfStatement {},
          CC.ForStatement {},
          CC.Return (Just (CC.Variable _ "dst")) _
          ] -> Just "__solidvm_b16decode"
        _ -> Nothing
      _ -> Nothing
  where
    bytesBody match =
      case (CC._funcArgs theFunction, CC._funcVals theFunction, CC._funcContents theFunction) of
        ( [(Just "b", CC.IndexedType _ SVMType.Bytes {} _)],
          [(Nothing, CC.IndexedType _ SVMType.Bytes {} _)],
          Just body
          ) -> match body
        _ -> Nothing

-- | The variable a parameter was bound to before 'storageCopyForkActive': the
-- caller's own variable for an array or struct in memory, and otherwise a new
-- one holding the argument as it came. Kept only so that blocks before the
-- fork replay as they ran.
parameterBeforeCopyRules :: MonadSM m => SVMType.Type -> Value -> Maybe Variable -> Maybe CC.Location -> m Variable
parameterBeforeCopyRules typ v given mLoc = do
  currentBlockNum <- BlockHeader.number . Env.blockHeader <$> getEnv
  -- Helium network ID = 114784819836269
  let heliumPassByRefForkBlock = 33918 :: Integer
      passByRefEnabled = not (Conf.networkID (networkConfig ethConf) == 114784819836269 && currentBlockNum < heliumPassByRefForkBlock)
  case given of
    Just var | passByRefEnabled -> case (v, mLoc) of
      (SArray _ _, Just CC.Memory) -> pure var
      (SStruct _ _, Just CC.Memory) -> pure var
      (SArray _ _, Nothing) -> pure var
      (SStruct _ _, Nothing) -> pure var
      _ -> liftIO $ fmap (Variable typ) $ newIORef v
    _ -> liftIO $ fmap (Variable typ) $ newIORef v

-- | Like runTheCall but accepts optional Variables for pass-by-reference semantics.
-- For memory arrays/structs, if a Variable is provided, it's used directly instead
-- of creating a new IORef wrapper. This allows modifications to propagate to caller.
runTheCallWithVars ::
  MonadSM m =>
  Address ->
  Address ->
  CC.Contract ->
  SolidString ->
  Keccak256 ->
  CC.CodeCollection ->
  CC.Func ->
  ValList ->
  [Variable] ->  -- Variables for pass-by-reference (may be shorter than ValList)
  CallValidation ->
  Bool ->
  Bool ->
  m (Maybe Value)
-- EXPERIMENT (SOLIDVM_AST_INTRINSICS=1): the same canonical hex-helper
-- substitution FastUIntIR performs, applied on the interpreted path.
runTheCallWithVars _ _ contract' funcName _ _ theFunction argVals' _ _ _ _
  | astIntrinsicsEnabled,
    not (Conf.svmTrace (Conf.debugConfig ethConf)),
    Just builtin <- canonicalHostBuiltin contract' funcName theFunction = do
      Metered.functionEntry (ValueArguments argVals')
      Just <$> callBuiltin builtin argVals'
runTheCallWithVars address' codeAddr contract' funcName hsh cc theFunction argVals' argVars validation ro ff = do
  Metered.functionEntry (ValueArguments argVals')
  let !returnNamesAndTypes = [(n, t) | (Just n, CC.IndexedType _ t _) <- CC._funcVals theFunction]
  !returns <- traverse (\(n, t) -> (n,) <$> createDefaultValueWith (decrementGas 1) cc contract' t) returnNamesAndTypes

  -- Each use of a modifier keeps its own arguments.
  theModifiers' <- forM (CC._funcModifiers theFunction) $ \(name, margList) -> do
    case M.lookup name (contract' ^. CC.modifiers) of
      Just theModifier -> do
        return $ Just (theModifier, margList)
      Nothing -> if name `elem` contract' ^. CC.parents then return Nothing else throw (MissingField "modifier not found" (labelToString name))
  let !theModifiers = catMaybes theModifiers'

  argVals <- case validation of
    AlreadyValidated -> pure argVals'
    NeedsValidation argExps -> validateFunctionArguments cc contract' funcName argExps theFunction argVals' >>= \case
      Just (_, av) -> pure av
      Nothing ->
        let mismatchInfo = formatArgMismatch $ zip argVals' (map (CC.indexedTypeType . snd) (CC._funcArgs theFunction))
        in throw (TypeError ("argument type mismatch in '" ++ labelToString funcName ++ "'") mismatchInfo)

  -- Extract args with location info: (name, Maybe Location, value)
  let !argsWithLocRaw =
          let argMeta = CC._funcArgs theFunction
              go [(n, it@(CC.IndexedType _ SVMType.Variadic _))] [SVariadic vs'] = [(n, it, SVariadic vs')]
              go [(n, it@(CC.IndexedType _ SVMType.Variadic _))] vs' = [(n, it, SVariadic vs')]
              go [] _ = []
              go _ [] = []
              go ((n,it):nts) (v:vs') =
                let v' = coerceType contract' cc (CC.indexedTypeType it) v
                 in (n, it, v') : go nts vs'
           in go argMeta argVals
  argsWithLoc <- forM argsWithLocRaw $ \(n, it, v) -> do
    checked <- coerceDeclaredValue contract' cc (CC.indexedTypeType it) v
    pure (n, it, checked)
  -- Build locals: (name, value) pairs for both args and returns
  let locals = [(n, CC.indexedTypeType it, v) | (n, it, v) <- argsWithLoc]
            ++ zipWith (\(n,t) (_,v) -> (Just n,t,v)) returnNamesAndTypes returns
  -- Build location map for args
  let argLocations = [(n, CC.indexedTypeLocation it) | (n, it, _) <- argsWithLoc]
  forked <- storageCopyForkActive
  localVars1 <-
    forM (zip3 locals (map Just argVars ++ repeat Nothing) (map snd argLocations ++ repeat Nothing)) $ \((n, typ, v), given, mLoc) -> do
      newVar <-
        if forked
          then do
            -- A parameter declared memory holds a copy of what is in storage. An
            -- array or struct the caller has in memory is shared with it: the
            -- parameter holds the caller's own, not the checked copy of it.
            shared <- traverse weakGetVar given
            held <- case (v, mLoc, shared) of
              (SReference _, Just location, _) | location /= CC.Storage -> toMemory typ v
              (SArray {}, _, Just own@SArray {}) -> memoryValue own
              (SStruct {}, _, Just own@SStruct {}) -> memoryValue own
              _ -> memoryValue v
            liftIO $ Variable typ <$> newIORef held
          else parameterBeforeCopyRules typ v given mLoc
      typed <- typedVariable typ newVar
      return (n, typed)
  let args = [(fromMaybe "" n, v) | (n, _, v) <- argsWithLoc]

  val' <- withCallInfo address' codeAddr contract' funcName hsh cc (M.fromList [(n, v) | (Just n, v) <- localVars1, n /= ""]) ro ff $ do -- [(n, (t, Constant v)) | (n, (t, v)) <- locals]
    setCallArguments (map snd $ take (length argsWithLoc) localVars1)
    matchedArgvals <- forM theModifiers $ \(modi, margList) -> do
      vs <- argsToVals margList
      let argMeta = [(n, CC.indexedTypeType it) | (n, it) <- CC._modifierArgs modi]
      return $ zip argMeta vs
    -- ++ (map (\(x,y) -> (T.unpack x, y)) (concat matchedArgvals)) --modArgsToBeLocals

    onTraced $ do
      liftIO $ putStrLn $ "            args: " ++ show (map fst args)
      when (not $ null returns) $ liftIO $ putStrLn $ "    named return: " ++ show (map fst returns)

    -- let myCombinerForEfficiency xs [] = return xs
    --     myCombinerForEfficiency xs ((n,(t,v)):ys) = do
    --       newVar <- liftIO $ fmap Variable $ newIORef v
    --       myCombinerForEfficiency ((n, (t, newVar)) : xs) ys

    -- theCallInfo <- getCurrentCallInfo
    -- when (True || (not $ null matchedArgvals)) $ error (show theCallInfo)
    let !commands = fromMaybe (throw (MissingField "Function call: function has been declared but not defined" (labelToString funcName))) $ CC._funcContents theFunction
    let modContentsList = map (\(m, _) -> fromMaybe (throw (MissingField "Function call: Modifier has been declared but not defined" (show $ CC._modifierContext m))) (CC._modifierContents m)) theModifiers
    -- What a function returns as memory is a copy of what is in storage, taken
    -- when the body returns and before the rest of a modifier runs.
    let asDeclared (CC.IndexedType _ t location) place@SReference {} | location == Just CC.Memory = toMemory t place
        asDeclared _ other = pure other
        asReturned returned = case (returned, map snd $ CC._funcVals theFunction) of
          (STuple items, declared) | V.length items == length declared ->
            STuple . V.fromList <$> for (zip declared $ V.toList items) (\(it, item) -> Constant <$> (asDeclared it =<< weakGetVar item))
          (_, [it]) -> asDeclared it returned
          _ -> pure returned
    val <- runModifiersAndStatements (zip matchedArgvals modContentsList) $
      (if forked then traverse asReturned else pure) =<< runStatementBlock commands

    let findNamedReturns = do
          case returns of
            [] -> return Nothing
            [(name, _)] -> do
              -- We have to break this up because
              -- SolidVM cannot distinguish between
              -- a value and single-tupled value
              currentCallInfo <- getCurrentCallInfo
              let mReturnVar = M.lookup name . NE.head $ localVariables currentCallInfo
              case mReturnVar of
                Nothing -> throw (UnknownVariable "findNamedReturns" (labelToString name))
                Just returnVar -> Just <$> getVar returnVar
            xs ->
              Just . STuple . V.fromList <$> do
                currentCallInfo <- getCurrentCallInfo
                for (fst <$> xs) $ \name -> do
                  let mReturnVar = M.lookup name . NE.head $ localVariables currentCallInfo
                  case mReturnVar of
                    Nothing -> throw (UnknownVariable "findNamedReturns" (labelToString name))
                    Just returnVar -> Constant <$> getVar returnVar
    -- Check if library function should return a value but didn't
    -- Only error for libraries (to catch stub functions like Poseidon)
    -- Regular contracts may have legacy code that relied on SNULL behavior
    let isLibrary = CC._contractType contract' == CC.LibraryType
    let checkMissingReturn mVal = case mVal of
          Just v -> pure $ Just v
          Nothing -> if null (CC._funcVals theFunction) || not isLibrary
                     then pure Nothing  -- No return type, or not a library - allow old behavior
                     else throw (TypeError ("Library function '" ++ labelToString funcName ++ "' must return a value")
                                    "library function has declared return type but no implementation")
    val' <- case val of
      Nothing -> findNamedReturns >>= checkMissingReturn
      Just SNULL -> findNamedReturns >>= checkMissingReturn
      Just {} -> pure val
    for val' asReturned

  for_ val' $ \v -> do
    mTracer <- Mod.get (Mod.Proxy @(Maybe VmTracer))
    traceSetLastOutput mTracer (renderValueShallow v)

  return val'

logAssigningVariable :: MonadSM m => Value -> m ()
logAssigningVariable v = do
  valueString <- showSM v
  cntrct <- getCurrentContract
  onTracedSM cntrct $ liftIO $ putStrLn $ "            %%%% assigning variable: " ++ valueString

logVals :: (Show a, Show b, MonadIO m) => a -> b -> m ()
logVals val1 val2 =
  onTraced . liftIO $
    printf
      "            %%%% val1 = %s\n\
      \            %%%% val2 = %s\n"
      (show val1)
      (show val2)

--formatAddressWithoutColor : padded the address with 40 bytes
solidityExceptionHandlerHelper :: (MonadSM m, Ord k, IsString k) => M.Map k (Maybe (SolidString, SVMType.Type), [CC.Statement]) -> Integer -> SolidException -> m (Maybe Value)
solidityExceptionHandlerHelper cbm errCode exception = do
  case M.lookup "Panic" cbm of
    Nothing -> do
      case M.lookup "Nill" cbm of
        Nothing -> throwIO exception
        Just (_, stmts) -> do
          res' <-  runStatementBlock stmts
          return res'
    Just (mVar, block) -> do
      case mVar of
        Nothing -> do
          res' <-  runStatementBlock block
          return res'
        Just (varName, typ) -> do
          addTypedLocalVariable typ varName (SInteger errCode)
          res <- runStatementBlock block
          return res

solidityExceptionHandlerHelperRequire :: (MonadSM m, Ord k, IsString k) => M.Map k (Maybe (SolidString, SVMType.Type), [CC.Statement]) -> Maybe String -> m (Maybe Value)
solidityExceptionHandlerHelperRequire cbm s1  = do
  case M.lookup "Error" cbm of
          Nothing -> do
            case M.lookup "Nill" cbm of
              Nothing -> do
                _ <- require False s1
                return Nothing
              Just (_, stmts) -> do
                res' <-  runStatementBlock stmts
                return res'
          Just (mVar, block) -> do
            case mVar of
              Nothing -> do
                res' <-  runStatementBlock block
                return res'
              Just (varName, typ) -> do
                addTypedLocalVariable typ varName (SString (fromMaybe "Require Error" s1))
                res <- runStatementBlock block
                return res

solidityExceptionHandlerHelperAssert :: (MonadSM m, Ord k, IsString k) => M.Map k (Maybe (SolidString, SVMType.Type), [CC.Statement]) -> m (Maybe Value)
solidityExceptionHandlerHelperAssert cbm  = do
  case M.lookup "Error" cbm of
        Nothing -> do
          case M.lookup "Nill" cbm of
            Nothing -> do
              _ <- assert False
              return Nothing
            Just (_, stmts) -> do
              res' <-  runStatementBlock stmts
              return res'
        Just (mVar, block) -> do
          case mVar of
            Nothing -> do
              res' <-  runStatementBlock block
              return res'
            Just (varName, typ) -> do
              addTypedLocalVariable typ varName (SString "Assertion Error")
              res <- runStatementBlock block
              return res
{- BEN WILL REFACTOR THIS SOMEDAY -}
solidityExceptionHandler :: MonadSM m => (M.Map SolidString (Maybe (SolidString, SVMType.Type), [CC.Statement])) -> SolidException -> m (Maybe Value)
solidityExceptionHandler catchBlockMap ex =
  case ex of
    InternalError{} -> throwIO ex
    TypeError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 2 ex
      return res
    ArithmeticException{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 4 ex
      return res
    InvalidArguments{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 3 ex
      return res
    IndexOutOfBounds{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 4 ex
      return res
    UnsupportedFeature{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 5 ex
      return res
    MissingField{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 6 ex
      return res
    MissingType{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 7 ex
      return res
    DuplicateDefinition{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 8 ex
      return res
    ArityMismatch{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 9 ex
      return res
    UnknownFunction{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 10 ex
      return res
    UnknownVariable{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 11 ex
      return res
    DivideByZero{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 12 ex
      return res
    (Require s1) -> do
      res <- solidityExceptionHandlerHelperRequire catchBlockMap s1
      return res
    (Assert) -> do
      res <- solidityExceptionHandlerHelperAssert catchBlockMap
      return res
    MissingCodeCollection{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 13 ex
      return res
    InaccessibleChain{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 14 ex
      return res
    InvalidWrite{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 15 ex
      return res
    MalformedData{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 17 ex
      return res
    TooMuchGas{} -> throwIO ex
    PaymentError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 19 ex
      return res
    ParseError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 20 ex
      return res
    UnknownConstant{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 21 ex
      return res
    UnknownStatement{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 22 ex
      return res
    ReservedWordError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 23 ex
      return res
    ModifierError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 24 ex
      return res
    ImmutableError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 25 ex
      return res
    FailedToAttainRunTimCode{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 26 ex
      return res
    TooManyResultsError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 27 ex
      return res
    TooManyCooks{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 28 ex
      return res
    UserDefinedError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 29 ex
      return res
    InvalidChain{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 30 ex
      return res
    GeneralMetaProgrammingError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 31 ex
      return res
    RevertError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 33 ex
      return res
    (CustomError _ s2 vals) -> do
      let name = T.pack s2
      case M.lookup name catchBlockMap of
        Nothing -> solidityExceptionHandlerHelper catchBlockMap 34 ex
        Just (Nothing, _) -> solidityExceptionHandlerHelper catchBlockMap 34 ex
        Just (Just (name', typ), block) -> do
          mapM_ (const Metered.localWrite) (drop 1 vals)
          addCatchArgument typ name' (listToMaybe $ reverse vals)
          runStatementBlock block
    DuplicateContract{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 35 ex
      return res
    OldForeignPragmaError{} -> do
      res <- solidityExceptionHandlerHelper catchBlockMap 36 ex
      return res

solidVMExceptionHelper :: (MonadSM m) => M.Map SolidString (Maybe [SolidString], [CC.Statement]) -> m (Maybe Value) -> m (Maybe Value)
solidVMExceptionHelper x y = case M.lookup "" x of
  Nothing -> y
  Just (_, block) -> do
    res <- runStatementBlock block
    return res

solidVMExceptionHandler :: (MonadSM m) => (M.Map SolidString (Maybe [SolidString], [CC.Statement])) -> SolidException -> m (Maybe Value)
solidVMExceptionHandler catchBlockMap ex =
  case ex of
    InternalError{} -> throwIO ex
    (ArithmeticException s1 s2) ->
      case M.lookup "ArithmeticException" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ArithmeticException s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (InvalidArguments s1 s2) ->
      case M.lookup "InvalidArguments" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (InvalidArguments s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (IndexOutOfBounds s1 s2) ->
      case M.lookup "IndexOutOfBounds" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (IndexOutOfBounds s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (ParseError s1 s2) ->
      case M.lookup "ParseError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ParseError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (Require s1) ->
      case M.lookup "Require" catchBlockMap of
        Nothing -> do
          case M.lookup "" catchBlockMap of
            Nothing -> do
              _ <- require False s1
              return Nothing
            Just (_, stmts) -> do
              res' <- runStatementBlock stmts
              return res'
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (Assert) ->
      case M.lookup "Assert" catchBlockMap of
        Nothing -> do
          case M.lookup "" catchBlockMap of
            Nothing -> do
              _ <- assert False
              return Nothing
            Just (_, stmts) -> do
              res' <- runStatementBlock stmts
              return res'
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UnknownFunction s1 s2) ->
      case M.lookup "UnknownFunction" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UnknownFunction s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UnknownConstant s1 s2) ->
      case M.lookup "UnknownConstant" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UnknownConstant s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UnknownVariable s1 s2) ->
      case M.lookup "UnknownVariable" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UnknownVariable s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UnknownStatement s1 s2) ->
      case M.lookup "UnknownStatement" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UnknownStatement s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (DivideByZero s1) ->
      case M.lookup "DivideByZero" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (DivideByZero s1)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (MissingCodeCollection s1 s2) ->
      case M.lookup "MissingCodeCollection" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (MissingCodeCollection s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (InaccessibleChain s1 s2) ->
      case M.lookup "InaccessibleChain" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (InaccessibleChain s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (InvalidWrite s1 s2) ->
      case M.lookup "InvalidWrite" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (InvalidWrite s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (MalformedData s1 s2) ->
      case M.lookup "MalformedData" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (MalformedData s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    TooMuchGas{} -> throwIO ex
    (PaymentError s1 s2) ->
      case M.lookup "PaymentError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (PaymentError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (TooManyResultsError s1 s2) ->
      case M.lookup "TooManyResultsError" catchBlockMap of
        Nothing -> throw (TooManyResultsError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (TooManyCooks s1 s2) ->
      case M.lookup "TooManyCooks" catchBlockMap of
        Nothing -> throw (TooManyCooks s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (GeneralMetaProgrammingError s1 s2) ->
      case M.lookup "GeneralMetaProgrammingError" catchBlockMap of
        Nothing -> throw (GeneralMetaProgrammingError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (InvalidChain s1 s2) ->
      case M.lookup "InvalidChain" catchBlockMap of
        Nothing -> throw (InvalidChain s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (CustomError s1 s2 vals) -> do
      let name = T.pack s2
      case M.lookup name catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (CustomError s1 (labelToString name) vals)
        Just (args, block) -> do
          ctract <- getCurrentContract
          (_, cc) <- getCurrentCodeCollection
          let declaration = fromMaybe (throw (InvalidArguments "Invalid error type." s2)) $
                M.lookup name (CC._errors ctract) <|> M.lookup name (CC._flErrors cc)
          forM_ (zip3 (fromMaybe [] args) declaration (map Just vals ++ repeat Nothing)) $ \(param, (_, typ, _), val) ->
            addCatchArgument (CC.indexedTypeType typ) param val
          runStatementBlock block
    (TypeError s1 s2) -> do
      case M.lookup "TypeError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (TypeError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UnsupportedFeature s1 s2) -> do
      case M.lookup "UnsupportedFeature" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UnsupportedFeature s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (MissingField s1 s2) -> do
      case M.lookup "MissingField" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (MissingField s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (RevertError s1 s2) -> do
      case M.lookup "RevertError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (RevertError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (MissingType s1 s2) -> do
      case M.lookup "MissingType" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (MissingType s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (DuplicateDefinition s1 s2) -> do
      case M.lookup "DuplicateDefinition" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (DuplicateDefinition s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (DuplicateContract s1) -> do
      case M.lookup "DuplicateContract" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (DuplicateContract s1)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (ArityMismatch s1 i1 i2) -> do
      case M.lookup "ArityMismatch" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ArityMismatch s1 i1 i2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (ModifierError s1 s2) -> do
      case M.lookup "ModifierError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ModifierError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (ReservedWordError s1 s2) -> do
      case M.lookup "ReservedWordError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ReservedWordError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (ImmutableError s1 s2) -> do
      case M.lookup "ImmutableError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (ImmutableError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (FailedToAttainRunTimCode s1 s2) -> do
      case M.lookup "FailedToAttainRunTimCode" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (FailedToAttainRunTimCode s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (OldForeignPragmaError s1 s2) -> do
      case M.lookup "OldForeignPragmaError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (OldForeignPragmaError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res
    (UserDefinedError s1 s2) -> do
      case M.lookup "UserDefinedError" catchBlockMap of
        Nothing -> solidVMExceptionHelper catchBlockMap $ throw (UserDefinedError s1 s2)
        Just (_, block) -> do
          res <- runStatementBlock block
          return res

-- A literal may fit several parameter types. A typed integer may only widen
-- to a type that can represent its full range, regardless of its current value.
acceptsArgument :: Maybe SVMType.Type -> Value -> SVMType.Type -> Bool
acceptsArgument _ _ SVMType.Variadic = True
acceptsArgument Nothing (SIntegral n) (SVMType.Int signed width) =
  let bound = 2 ^ (8 * fromMaybe 32 width - if signed == Just True then 1 else 0)
  in n >= (if signed == Just True then negate bound else 0) && n < bound
acceptsArgument (Just (SVMType.Int src w)) _ (SVMType.Int dst w') =
  let a = fromMaybe 32 w
      b = fromMaybe 32 w'
  in if src == dst then a <= b else src == Just False && dst == Just True && a < b
acceptsArgument _ (SIntegral _) SVMType.Decimal = True
acceptsArgument _ (SIntegral _) _ = False
acceptsArgument _ _ SVMType.Int{} = False
acceptsArgument (Just (SVMType.Address payable)) _ (SVMType.Address required) = payable || not required
acceptsArgument Nothing (SString s) (SVMType.Bytes _ width) = fitsBytes width (DT.encodeUtf8 $ T.pack s)
acceptsArgument Nothing (SBytes bs) (SVMType.Bytes _ width) = fitsBytes width bs
acceptsArgument (Just SVMType.String{}) _ SVMType.Bytes{} = False
acceptsArgument (Just (SVMType.Bytes _ a)) _ (SVMType.Bytes _ b) = case (a, b) of
  (Just n, Just m) -> n <= m
  _ -> a == b
acceptsArgument (Just (SVMType.Array src n)) _ (SVMType.Array dst m) =
  n == m && SVMType.typeEquals src dst
acceptsArgument _ _ _ = True

fitsBytes :: Integral n => Maybe n -> B.ByteString -> Bool
fitsBytes width bs = maybe True ((B.length bs <=) . fromIntegral) width

-- Keep the caller's expression types until dispatch. Never evaluate an
-- argument again, including when a variadic argument supplied several values.
overloadArguments :: MonadSM m => CC.ArgList -> ValList -> m [SVMType.Type -> Bool]
overloadArguments exprs vals = do
  frame <- getCurrentCallInfoIfExists
  let local (TypedVariable t _) = Just t
      local (Variable t _) = Just t
      local _ = Nothing
      infer f = expressionType (codeCollection f) (currentContract f) (M.mapMaybe local $ NE.head $ localVariables f)
      declared (CC.FunctionCall _ (CC.Variable _ n) _) | Just t <- Types.builtin n = Just t
      declared e = case frame >>= (`infer` e) of
        Just (SVMType.Int Nothing _) -> Nothing
        Just SVMType.Variadic -> Nothing
        t -> t
      accepts (Just e) v | isIntegerLiteral e = acceptsArgument Nothing v
      accepts (Just CC.StringLiteral{}) v = acceptsArgument Nothing v
      accepts (Just CC.HexaLiteral{}) v = acceptsArgument Nothing v
      accepts (Just CC.ArrayExpression{}) v = acceptsArgument Nothing v
      accepts expr v = acceptsArgument (Just $ fromMaybe (typeOfValue v) (expr >>= declared)) v
  pure $ zipWith accepts (map Just exprs ++ repeat Nothing) vals

-- checks if an argument list is valid for a given function signature
validateFunctionArguments :: MonadSM m => CC.CodeCollection -> CC.Contract -> SolidString -> CC.ArgList -> CC.Func -> ValList -> m (Maybe (CC.Func, ValList))
validateFunctionArguments cc contract' name exprs func argVals = do
  mapM_ chargeInnerAggregates argVals
  case CC._funcOverload func of
    [] -> fmap (func,) <$> testMatch func
    others -> do
      actual <- overloadArguments exprs argVals
      let matches f = compatible actual (map (CC.indexedTypeType . snd) $ CC._funcArgs f)
          compatible _ [SVMType.Variadic] = True
          compatible [] [] = True
          compatible (a:as) (t:ts) = a t && compatible as ts
          compatible _ _ = False
      select Nothing (filter matches (func : others))
  where
    select found [] = pure found
    select found (f:fs) = testMatch f >>= \case
      Nothing -> select found fs
      Just vs -> case found of
        Nothing -> select (Just (f {CC._funcOverload = []}, vs)) fs
        Just _ -> throw (TypeError "ambiguous overload" (labelToString name))
    argValsLength = length argVals
    testMatch :: MonadSM m => CC.Func -> m (Maybe ValList)
    testMatch tf = mapArgValues tf >>= \case
      Nothing -> pure Nothing
      Just typedValues -> sequence <$> traverse marshalValue typedValues >>= \case
        Just vals' -> pure $ Just vals'
        Nothing -> pure . bool Nothing (Just argVals) $ null (CC._funcOverload func) && testValidVariadic tf
    testValidVariadic :: CC.Func -> Bool
    testValidVariadic tf =
      case unsnoc (CC._funcArgs tf) of
        Just ([], (_, x)) | CC.indexedTypeType x == SVMType.Variadic -> True
        Just (xs, (_, x)) | CC.indexedTypeType x == SVMType.Variadic -> argValsLength >= length xs
        _ -> False
    marshalValue :: MonadSM m => (SVMType.Type, Value) -> m (Maybe Value)
    marshalValue pair = do
      blockNumber <- BlockHeader.number . Env.blockHeader <$> getEnv
      if isArgumentTypeForkActive blockNumber then marshalIn contract' pair else marshalBeforeArgumentTypes pair
    -- The check as it stood before the argument type fork.
    marshalBeforeArgumentTypes :: MonadSM m => (SVMType.Type, Value) -> m (Maybe Value)
    marshalBeforeArgumentTypes (t, v) =
      -- These cases might not be all inclusive of all valid combinations.
      case (v, t) of
        (SIntegral i, SVMType.Int _ _) -> pure . Just $ SInteger i
        -- (SInteger i, SVMType.String _) -> pure . Just . SString $ show i
        (SIntegral i, SVMType.Address b) -> pure . Just $ SAddress (fromInteger i) b
        (SIntegral i, SVMType.UnknownLabel _) -> pure . Just $ SAddress (fromInteger i) False
        (SIntegral i, SVMType.Decimal) -> pure . Just . SDecimal $ fromInteger i
        (SDecimal d, SVMType.Decimal) -> pure . Just $ SDecimal d
        (SString s, SVMType.String _) -> pure . Just $ SString s
        (SString s, SVMType.Bytes _ _) -> pure . Just $ SBytes $ DT.encodeUtf8 $ T.pack s
        (SBytes bs, SVMType.Bytes _ _) -> pure . Just $ SBytes bs
        -- (SString s, SVMType.Address b) -> pure $ flip SAddress b <$> stringAddress s
        (SBool b, SVMType.Bool) -> pure . Just $ SBool b
        (SAddress a _, SVMType.Address b) -> pure . Just $ SAddress a b
        -- (SAddress a _, SVMType.String _) -> pure . Just . SString $ show a
        (SAddress a _, SVMType.Int _ _) -> pure . Just . SInteger . fromIntegral $ unAddress a
        (SEnumVal r x y, SVMType.UnknownLabel u) -> pure . bool Nothing (Just $ SEnumVal r x y) $ r == u
        (SStruct r x, SVMType.UnknownLabel u) ->
          -- Allow anonymous structs (empty name) to match any struct type
          if r == stringToLabel "" || r == u
            then pure . Just $ SStruct u x
            else pure Nothing
        (SContract r x, SVMType.UnknownLabel u) -> pure . bool Nothing (Just $ SContract r x) $ r == u
        (SArray _ vs, SVMType.Array y ml) ->
          if (Just $ V.length vs) `SVMType.maybeEq` (fromIntegral <$> ml)
            then fmap (SArray y) . sequence <$> traverse (fmap (fmap Constant) . marshalBeforeArgumentTypes . (y,) <=< getVar) vs
            else pure Nothing
        (SArray _ vs, SVMType.Variadic) -> Just . SVariadic . V.toList <$> traverse getVar vs
        (SVariadic x, SVMType.Variadic) -> pure . Just $ SVariadic x
        (SVariadic vs, SVMType.Array y ml) ->
          if (Just $ length vs) `SVMType.maybeEq` (fromIntegral <$> ml)
            then fmap (SArray y . V.fromList . map Constant) . sequence <$> traverse (marshalBeforeArgumentTypes . (y,)) vs
            else pure Nothing
        (r@(SReference _), _) -> pure $ Just r
        (SNULL, t') -> Just <$> createDefaultValueWith (decrementGas 1) cc contract' t'
        _ -> pure Nothing
    -- The argument as a value of the declared type, or nothing when it cannot
    -- be one. A value keeps its type. A number is all a caller has for an
    -- address, an enum or a contract, so it is read as the one declared. The
    -- names in the type are resolved in the given contract.
    marshalIn :: MonadSM m => CC.Contract -> (SVMType.Type, Value) -> m (Maybe Value)
    marshalIn owner (t, v) =
      case (v, t) of
        (SReference _, _) -> pure $ Just v
        (SNULL, _) -> Just <$> createDefaultValueWith (decrementGas 1) cc owner t
        (SIntegral i, SVMType.Int _ _) -> pure . Just $ SInteger i
        (SIntegral i, SVMType.Address b) -> pure $ addressOf b i
        (SIntegral i, SVMType.Decimal) -> pure . Just . SDecimal $ fromInteger i
        (SDecimal d, SVMType.Decimal) -> pure . Just $ SDecimal d
        (SString s, SVMType.String _) -> pure . Just $ SString s
        (SString s, SVMType.Bytes _ _) -> pure . Just $ SBytes $ DT.encodeUtf8 $ T.pack s
        (SBytes bs, SVMType.Bytes _ _) -> pure . Just $ SBytes bs
        (SBool b, SVMType.Bool) -> pure . Just $ SBool b
        (SAddress a _, SVMType.Address b) -> pure . Just $ SAddress a b
        (SMap {}, SVMType.Mapping {}) -> pure $ Just v
        (SArray _ vs, SVMType.Array y ml) ->
          if (Just $ V.length vs) `SVMType.maybeEq` (fromIntegral <$> ml)
            then fmap (SArray y) . sequence <$> traverse (fmap (fmap Constant) . marshalIn owner . (y,) <=< getVar) vs
            else pure Nothing
        (SArray _ vs, SVMType.Variadic) -> Just . SVariadic . V.toList <$> traverse getVar vs
        (SVariadic x, SVMType.Variadic) -> pure . Just $ SVariadic x
        (SVariadic vs, SVMType.Array y ml) ->
          if (Just $ length vs) `SVMType.maybeEq` (fromIntegral <$> ml)
            then fmap (SArray y . V.fromList . map Constant) . sequence <$> traverse (marshalIn owner . (y,)) vs
            else pure Nothing
        (_, SVMType.UnknownLabel u)
          | Just members <- enumMembers cc owner t -> pure $ case v of
              SEnumVal r _ _ | r == u -> Just v
              SIntegral i | i >= 0, member : _ <- drop (fromInteger i) members -> Just $ SEnumVal u member (fromInteger i)
              _ -> Nothing
          | Fields fieldOwner fields <- layout cc owner t -> case v of
              -- A struct written without a name is one of the declared type.
              SStruct r held | r == stringToLabel "" || r == u, M.keys held == sort (map fst fields) ->
                fmap (SStruct u . M.fromList) . sequence <$> for fields (\(field, fieldType) ->
                  -- A variadic field holds any values, kept as the array given.
                  if fieldType == SVMType.Variadic
                    then pure $ Just (field, held M.! field)
                    else fmap ((field,) . Constant) <$> (marshalIn fieldOwner . (fieldType,) =<< getVar (held M.! field)))
              _ -> pure Nothing
          | otherwise -> pure $ case v of
              SContract r _ | r == u -> Just v
              SIntegral i -> addressOf False i
              _ -> Nothing
        _ -> pure Nothing
    addressOf payable i
      | i >= 0 && i < 2 ^ (160 :: Int) = Just $ SAddress (fromInteger i) payable
      | otherwise = Nothing
    mapArgValues :: MonadSM m => CC.FuncF a -> m (Maybe [(SVMType.Type, Value)])
    mapArgValues theFunc =
        let go [(_, CC.IndexedType _ SVMType.Variadic _)] [SVariadic args] = pure $ Just [(SVMType.Variadic, SVariadic args)]
            go [(_, CC.IndexedType _ SVMType.Variadic _)] args = pure $ Just [(SVMType.Variadic, SVariadic args)]
            go nts [SVariadic args] = go nts args
            go nts@(_:_:_) [SArray _ args] = go nts . V.toList =<< traverse getVar args
            go ((_, CC.IndexedType _ t _):nts) (v:args) = (((t, v):) <$>) <$> go nts args
            go [] [] = pure $ Just []
            go _ _ = pure Nothing
         in go (CC._funcArgs theFunc) argVals

-- | Facts about the parent block, for the @block.prev*@ builtins: an explicit
-- override (tests) or the parent's block summary; blocks whose parent is
-- unknown (or predates stake-weighted selection) see no facts.
getPrevBlockFacts :: MonadSM m => m ProposalFacts
getPrevBlockFacts = do
  env' <- getEnv
  case Env.prevBlock env' of
    Just facts -> pure facts
    Nothing ->
      maybe noProposalFacts bSumProposalFacts
        <$> A.lookup (A.Proxy @BlockSummary) (BlockHeader.parentHash $ Env.blockHeader env')
