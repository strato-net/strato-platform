{-# LANGUAGE DeriveFunctor #-}
{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeOperators #-}

module Blockchain.SolidVM.CodeCollectionDB
  ( CompilationError (..),
    MemCompilerT (..),
    runMemCompilerT,
    DeploymentBlock (..),
    ParseOptions (..),
    defaultParseOptions,
    parseSource,
    parseSourceWith,
    parseSourceWithAnnotations,
    compileSourceNoInheritance,
    compileSource,
    compileSourceWith,
    codeCollectionFromSourceWith,
    codelessImports,
    codeCollectionFromHashWith,
    compileSourceWithAnnotations,
    compileSourceWithAnnotationsWithoutImports,
    codeCollectionFromSource,
    codeCollectionFromHash,
  )
where

import Blockchain.DB.CodeDB
import Blockchain.DB.MemAddressStateDB
import Blockchain.Data.AddressStateDB
import Blockchain.SolidVM.Exception hiding (assert)
import Blockchain.SolidVM.ImportResolver
import Blockchain.SolidVM.Metrics
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Keccak256
import Control.Applicative ((<|>))
import Control.DeepSeq (force)
import Control.Exception hiding (TypeError)
import Control.Lens hiding (Context, assign, bimap, from, to)
import Control.Monad (filterM, foldM, when)
import qualified Control.Monad.Change.Alter as A
import Control.Monad.IO.Class
import Control.Monad.Trans.Class
import Control.Monad.Trans.Except
import qualified Data.Aeson as Aeson
import Data.Bifunctor (bimap, first)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import Data.Default
import Data.Foldable (foldrM)
import GHC.Compact (Compact, compact, getCompact)
import qualified Data.Cache.LRU as LRU
import Data.IORef
import Data.Map (Map)
import qualified Data.Map as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.Source
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import SolidVM.CodeCollectionTools
import SolidVM.Model.CodeCollection
import qualified SolidVM.Model.CodeCollection.Def as Def
import SolidVM.Model.SolidString
import SolidVM.Solidity.Parse.Declarations
import qualified SolidVM.Solidity.Parse.Fast.Parser as Fast
import SolidVM.Solidity.Parse.File (File (..))
import SolidVM.Solidity.Parse.ParserTypes
import qualified SolidVM.Solidity.StaticAnalysis.Functions.ConstantFunctions as ConstantFunctions
import SolidVM.Solidity.StaticAnalysis.Optimizer as O
import qualified SolidVM.Solidity.StaticAnalysis.Statements.MultipleDeclarations as MultipleDeclarations
import qualified SolidVM.Solidity.StaticAnalysis.Typechecker as TypeChecker
import System.IO.Unsafe
import Text.Parsec.Error

data CompilationError
  = PEx ParseError
  | IEx (SourceAnnotation T.Text)
  | TCEx [SourceAnnotation T.Text]
  | SVMEx (Positioned ((,) SolidException))
  deriving (Show)

newtype MemCompilerT m a = MemCompilerT {unMemCompilerT :: MainChainT (MemAddressStateDB (MemCodeDB m)) a}
  deriving (Functor, Applicative, Monad, MonadIO)

instance MonadTrans MemCompilerT where
  lift = MemCompilerT . MainChainT . MemAddressStateDB . lift . MemCodeDB . lift

instance {-# OVERLAPPING #-} Monad m => (Address `A.Alters` AddressState) (MemCompilerT m) where
  lookup p = MemCompilerT . MainChainT . A.lookup p
  insert p k = MemCompilerT . MainChainT . A.insert p k
  delete p = MemCompilerT . MainChainT . A.delete p

instance {-# OVERLAPPING #-} Monad m => A.Selectable Address AddressState (MemCompilerT m) where
  select = A.lookup

instance Monad m => (Keccak256 `A.Alters` DBCode) (MemCompilerT m) where
  lookup p = MemCompilerT . MainChainT . MemAddressStateDB . lift . A.lookup p
  insert p k = MemCompilerT . MainChainT . MemAddressStateDB . lift . A.insert p k
  delete p = MemCompilerT . MainChainT . MemAddressStateDB . lift . A.delete p

runMemCompilerT :: Monad m => MemCompilerT m a -> m a
runMemCompilerT = runNewMemCodeDB . runNewMemAddressStateDB . runMainChainT . unMemCompilerT

-- Apply/catchup touches far more than 10 contracts (DEC1DE, USDST, voucher,
-- oracles, user code), so the LRU holds well over 10 entries.
-- Keyed by (code hash, legacy operator precedence): the same source parses to
-- a different AST on either side of the operator-precedence fork.
-- Each entry lives in its own compact region: the GC neither traces nor copies it.
-- An entry records what each address it imports held when it was compiled; a
-- hit is used only while they still hold the same.
maxCacheSize :: Integer
maxCacheSize = 128

{-# NOINLINE unsafeCodeCacheIORef #-}
unsafeCodeCacheIORef :: IORef (LRU.LRU (Keccak256, Bool, Bool, Bool) ([(Address, Maybe CodePtr)], Compact CodeCollection))
unsafeCodeCacheIORef = unsafePerformIO $ newIORef $ LRU.newLRU (Just maxCacheSize)

codeCacheLookup :: (MonadIO m, A.Selectable Address AddressState m) => ParseOptions -> Keccak256 -> m (Maybe CodeCollection)
codeCacheLookup opts hsh = do
  entry <- liftIO $ do
    cache <- readIORef unsafeCodeCacheIORef
    case LRU.lookup (cacheKey opts hsh) cache of
      (cache', Just e) -> writeIORef unsafeCodeCacheIORef cache' >> pure (Just e)
      (_, Nothing) -> pure Nothing
  case entry of
    Just (targets, c) -> do
      unchanged <- if parseCheckImportTargets opts
        then and <$> traverse (\(a, code) -> (== code) <$> codeAt a) targets
        else pure True
      pure $ if unchanged then Just (getCompact c) else Nothing
    Nothing -> pure Nothing

codeCacheInsert :: (MonadIO m, HasCodeDB m, A.Selectable Address AddressState m) => ParseOptions -> Keccak256 -> CodeCollection -> m ()
codeCacheInsert opts hsh cc = do
  targets <- importTargets opts hsh
  liftIO $ do
    c <- compact cc
    modifyIORef' unsafeCodeCacheIORef (LRU.insert (cacheKey opts hsh) (targets, c))

cacheKey :: ParseOptions -> Keccak256 -> (Keccak256, Bool, Bool, Bool)
cacheKey opts hsh = (hsh, parseLegacyOperatorPrecedence opts, parseVariablesKeepTypes opts, parseTypedHashes opts)

codeAt :: A.Selectable Address AddressState m => Address -> m (Maybe CodePtr)
codeAt = fmap (fmap addressStateCodeHash) . A.select (A.Proxy :: A.Proxy AddressState)

-- | What each address imported by the stored source, directly or through an
-- imported contract, holds now.
importTargets :: (HasCodeDB m, A.Selectable Address AddressState m) => ParseOptions -> Keccak256 -> m [(Address, Maybe CodePtr)]
importTargets opts = fmap M.toList . from M.empty
  where
    from seen hsh = getCode hsh >>= maybe (pure seen) (foldM visit seen . addressImports opts)
    visit seen a
      | a `M.member` seen = pure seen
      | otherwise = codeAt a >>= \code -> case code of
          Just (SolidVMCode _ ch) -> from (M.insert a code seen) ch
          _ -> pure $ M.insert a code seen

data DeploymentBlock = UpquarkBlock Integer | HeliumBlock Integer
  deriving (Eq, Show)

-- | Parse-time switches. The VM derives them from the block being executed;
-- everything else (APIs, tooling, tests) uses 'defaultParseOptions'.
data ParseOptions = ParseOptions
  { -- | Parse with the pre-fork operator table. See
    -- 'SolidVM.Solidity.Parse.Statement.legacyExpression'.
    parseLegacyOperatorPrecedence :: Bool,
    -- | Recompile a cached collection whose imported addresses no longer hold
    -- what they held when it was compiled.
    parseCheckImportTargets :: Bool,
    -- | Refuse source that assigns or compares two variables of different
    -- types. It applies to source being created: see 'forStoredCode'.
    parseVariablesKeepTypes :: Bool,
    parseTypedHashes :: Bool,
    parseDeploymentBlock :: Maybe DeploymentBlock
  }
  deriving (Eq, Show)

defaultParseOptions :: ParseOptions
defaultParseOptions = ParseOptions {parseLegacyOperatorPrecedence = False, parseCheckImportTargets = True, parseVariablesKeepTypes = True, parseTypedHashes = False, parseDeploymentBlock = Nothing}

-- | The options for code a chain already holds. It was accepted by the rules
-- of its time and stays loadable, so the checks added since are left out.
forStoredCode :: ParseOptions -> ParseOptions
forStoredCode opts = opts {parseVariablesKeepTypes = False}

-- These Upquark and Helium deployments omitted the qualifier in IVaultPortal.
-- Keep the original bytes for hashing and storage.
portalVaultDeployments :: [(Keccak256, [DeploymentBlock])]
portalVaultDeployments =
  [ (keccak256FromHex "1c6a2f6dbfc1b42e013fcd0e07c97b7013d5e5f78180df608ef3e29b90564640", [UpquarkBlock 850721, HeliumBlock 838730])
  , (keccak256FromHex "f0050edf8f7643f99ecc7e59408cee731e5df067a0e0230c3ded078ab47fda29", [UpquarkBlock 951941, HeliumBlock 1012099])
  ]

qualifyPortalIntent :: Map T.Text T.Text -> Map T.Text T.Text
qualifyPortalIntent = M.adjust (qualify "fill" . qualify "fillWithAction") T.empty
  where
    qualify name = T.replace ("function " <> name <> "(Intent intent, address payoutTo")
                             ("function " <> name <> "(PortalIntent.Intent intent, address payoutTo")

parserStateFor :: ParseOptions -> ParserState
parserStateFor opts = withLegacyOperatorPrecedence (parseLegacyOperatorPrecedence opts) initialParserState

withAnnotations :: Monad m => (a -> m (Either CompilationError b)) -> a -> m (Either [SourceAnnotation T.Text] b)
withAnnotations f = fmap (first unwind) . f
  where
    unwind (PEx pe) = [parseErrorToAnnotation pe]
    unwind (IEx t) = [t]
    unwind (SVMEx (e, x)) = [T.pack (show e) <$ x]
    unwind (TCEx errs) = errs

parseSource :: T.Text -> T.Text -> Either CompilationError [SourceUnit]
parseSource = parseSourceWith defaultParseOptions

parseSourceWith :: ParseOptions -> T.Text -> T.Text -> Either CompilationError [SourceUnit]
parseSourceWith opts fileName src = bimap PEx unsourceUnits $ Fast.parseSolidity (parserStateFor opts) (T.unpack fileName) src

parseSourceWithAnnotations :: T.Text -> T.Text -> Either [SourceAnnotation T.Text] [SourceUnit]
parseSourceWithAnnotations fileName = runIdentity . withAnnotations (Identity . parseSource fileName)

compileSourceNoInheritance ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either CompilationError CodeCollection)
compileSourceNoInheritance = compileSourceNoInheritanceWith defaultParseOptions

compileSourceNoInheritanceWith ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either CompilationError CodeCollection)
compileSourceNoInheritanceWith opts isRunningTests typeCheck initCodeMap = runExceptT $ do
  let getNamedSUnits :: T.Text -> T.Text -> Either CompilationError (Positioned UnresolvedFileUnitsF)
      getNamedSUnits fileName src = do
        sourceUnits <- parseSourceWith opts fileName src
        foldrM (\u ufu -> maybe (pure ufu) (first (IEx . (<$ (def :: SourceAnnotation ()))) . mergeUnresolvedFileUnits ufu) =<< getNameAndUnit sourceUnits u) def sourceUnits

      userDefinedFromFile ss = M.fromList . catMaybes $ (\case (Alias _ alias typ) -> Just (alias, stringToLabel typ); _ -> Nothing) <$> ss
      getNameAndUnit ss = \case
        FLContract c -> do
          let ctrct = c & userDefined .~ userDefinedFromFile ss
          pure . Just $ def & ufuUnits . at (_contractName c) ?~ FUContract ctrct
        FLFunc name fdec ->
          pure . Just $ def & ufuUnits . at name ?~ FUFunction fdec
        FLConstant name cnst ->
          pure . Just $ def & ufuUnits . at name ?~ FUConstant cnst
        FLStruct name (Def.Struct fs _ a) ->
          let fls = (\(n, t) -> (n, t, a)) <$> fs
           in pure . Just $ def & ufuUnits . at name ?~ FUStruct fls
        FLEnum name (Def.Enum ns _ a) ->
          let fle = (ns, a)
           in pure . Just $ def & ufuUnits . at name ?~ FUEnum fle
        FLError name (Def.Error ps _ a) ->
          let fler = (\(n, t) -> (n, t, a)) <$> ps
           in pure . Just $ def & ufuUnits . at name ?~ FUError fler
        FLUsing u -> pure . Just $ def & ufuUnits . at (stringToLabel (show u)) ?~ FUUsing u
        Pragma _ n v ->
          pure . Just $ def & ufuPragmas . at (labelToString n) ?~ v
        Import _ i -> pure . Just $ def & ufuImports .~ [i]
        _ -> pure Nothing
  ufuMap <- except . fmap M.fromList . traverse (\(n, s) -> (n,) <$> getNamedSUnits n s) $ M.toList initCodeMap
  theCC <- withExceptT (\(x,t) -> IEx $ t <$ x) $ resolveImports (codeCollectionFromHashNoCacheWith opts isRunningTests False typeCheck) (\f -> either (const Nothing) Just . getNamedSUnits f) ufuMap
  pure $ force theCC

--- Don't typecheck in Slipstream!!!
compileSource ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either CompilationError CodeCollection)
compileSource = compileSourceWith defaultParseOptions

compileSourceWith ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either CompilationError CodeCollection)
compileSourceWith opts isRunningTests typeCheck mTT = do
  eCC <- compileSource'With opts isRunningTests typeCheck mTT
  pure $ first SVMEx . applyInheritanceFunctions =<< eCC

compileSource'With ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either CompilationError CodeCollection)
compileSource'With opts isRunningTests typeCheck mTT = do
  let applyInheritanceE = first SVMEx . applyInheritanceNoFunctions
  eCC <- compileSourceNoInheritanceWith opts isRunningTests typeCheck mTT
  pure $ case applyInheritanceE =<< eCC of
    Right cc -> O.detector <$> if typeCheck
          then typeCheckDetector cc
          else Right cc
    Left x -> Left x
  where
    typeCheckDetector ecc = case TypeChecker.detector' (TypeChecker.Rules isRunningTests (parseVariablesKeepTypes opts) (parseTypedHashes opts)) ecc <> ConstantFunctions.detector ecc <> MultipleDeclarations.detector ecc of
      [] -> Right ecc
      xs -> Left $ TCEx xs

compileSourceWithAnnotations ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  Bool ->
  Bool ->
  Map T.Text T.Text ->
  m (Either [SourceAnnotation T.Text] CodeCollection)
compileSourceWithAnnotations isRunningTests typeCheck =
  withAnnotations (compileSource isRunningTests typeCheck)

compileSourceWithAnnotationsWithoutImports ::
  Bool -> Bool -> Map T.Text T.Text -> Either [SourceAnnotation T.Text] CodeCollection
compileSourceWithAnnotationsWithoutImports isRunningTests typeCheck =
  runIdentity . runMemCompilerT . withAnnotations (compileSource isRunningTests typeCheck)

codeCollectionFromSource ::
  ( MonadIO m,
    HasCodeDB m,
    A.Selectable Address AddressState m
    -- , HasCodeCollectionDB m
  ) =>
  Bool ->
  Bool ->
  B.ByteString ->
  m (Keccak256, CodeCollection)
codeCollectionFromSource = codeCollectionFromSourceWith defaultParseOptions

codeCollectionFromSourceWith ::
  ( MonadIO m,
    HasCodeDB m,
    A.Selectable Address AddressState m
    -- , HasCodeCollectionDB m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  B.ByteString ->
  m (Keccak256, CodeCollection)
codeCollectionFromSourceWith opts isRunningTests typeCheck initCode = do
  let initList = case Aeson.decode $ BL.fromStrict initCode of
        Just l -> l
        Nothing -> case Aeson.decode $ BL.fromStrict initCode of
          Just m -> M.toList m
          Nothing -> [(T.empty, decodeUtf8 initCode)] -- for backwards compatibility
      initMap = M.fromList initList
      canonicalInitCode = case initList of
        [(t, src)] | T.null t -> encodeUtf8 src -- for backwards compatibility
        _ -> BL.toStrict $ Aeson.encode initList
      hsh = hash canonicalInitCode
      deployments = fromMaybe [] (lookup hsh portalVaultDeployments)
      historical = maybe False (`elem` deployments) (parseDeploymentBlock opts)
      -- A later deployment must not reuse or replace the stored contract's types.
      cacheable = null deployments || historical
  mcc <- if cacheable then codeCacheLookup opts hsh else pure Nothing
  case mcc of
    Just cc -> do
      recordCacheEvent CacheHit
      -- The cache outlives sandboxes: a simulated creation fills it while its
      -- addCode lands in a discarded overlay, so store the code on a hit too.
      _ <- addCode canonicalInitCode
      return (hsh, cc)
    Nothing -> do
      recordCacheEvent StorageWrite
      hsh' <- addCode canonicalInitCode
      ecc <- compileSourceWith opts isRunningTests typeCheck (if historical then qualifyPortalIntent initMap else initMap)
      let cc = case ecc of
            Right a -> a
            Left (PEx p) -> throw (ParseError "codeCollectionFromSource" (show p))
            Left (IEx p) -> throw (TypeError "codeCollectionFromSource" $ show p)
            Left (SVMEx (s, _)) -> throw s
            Left (TCEx xs) -> throw (TypeError "Typechecker" $ T.unpack (typeErrorToAnnotation xs))
      when cacheable $ do
        codeCacheInsert opts hsh cc
        codeCacheInsert (forStoredCode opts) hsh cc
      return $ assert (hsh == hsh') (hsh, cc)

-- | The addresses a submitted source imports that hold no SolidVM code.
-- Read from the source itself, so the answer does not depend on the cache.
codelessImports :: A.Selectable Address AddressState m => ParseOptions -> B.ByteString -> m [Address]
codelessImports opts = filterM (fmap (not . hasCode) . codeAt) . addressImports opts
  where
    hasCode = \case
      Just (SolidVMCode _ ch) -> ch /= unsafeCreateKeccak256FromWord256 0
      _ -> False

-- | The addresses a source imports.
addressImports :: ParseOptions -> B.ByteString -> [Address]
addressImports opts initCode = [a | (name, src) <- files, Right units <- [parseSourceWith opts name src], Import _ i <- units, AddressLiteral _ a <- [importPath i]]
  where
    files = fromMaybe [(T.empty, decodeUtf8 initCode)] $
      Aeson.decode (BL.fromStrict initCode) <|> (M.toList <$> Aeson.decode (BL.fromStrict initCode))
    importPath = \case
      Simple path _ -> path
      Qualified path _ _ -> path
      Braced _ path _ -> path

codeCollectionFromHash ::
  ( MonadIO m,
    HasCodeDB m,
    A.Selectable Address AddressState m
    -- , HasCodeCollectionDB m
  ) =>
  Bool ->
  Bool ->
  Keccak256 ->
  m CodeCollection
codeCollectionFromHash = codeCollectionFromHashWith defaultParseOptions

codeCollectionFromHashWith ::
  ( MonadIO m,
    HasCodeDB m,
    A.Selectable Address AddressState m
    -- , HasCodeCollectionDB m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  Keccak256 ->
  m CodeCollection
codeCollectionFromHashWith created isRunningTests typeCheck hsh = do
  let opts = forStoredCode created
  mcc <- codeCacheLookup opts hsh
  case mcc of
    Just cc -> do
      recordCacheEvent CacheHit
      return cc
    Nothing -> do
      recordCacheEvent CacheMiss
      cc <- codeCollectionFromHashNoCacheWith opts isRunningTests True typeCheck hsh
      codeCacheInsert opts hsh cc
      return cc

codeCollectionFromHashNoCacheWith ::
  ( HasCodeDB m,
    A.Selectable Address AddressState m
  ) =>
  ParseOptions ->
  Bool ->
  Bool ->
  Bool ->
  Keccak256 ->
  m CodeCollection
codeCollectionFromHashNoCacheWith created isRunningTests mergeFuncs typeCheck hsh =
  let opts = forStoredCode created in getCode hsh >>= \case
    Nothing -> throw (InternalError ("unknown code hash: " ++ show hsh))
    Just initCode -> do
      let initMap = case Aeson.decode $ BL.fromStrict initCode of
            Just l -> M.fromList l
            Nothing -> M.singleton T.empty (decodeUtf8 initCode)
          source = if hsh `elem` map fst portalVaultDeployments then qualifyPortalIntent initMap else initMap
      ecc <- (if mergeFuncs then compileSourceWith else compileSource'With) opts isRunningTests typeCheck source
      case ecc of
        Right a -> pure a
        Left (PEx p) -> throw (ParseError "codeCollectionFromHash" (show p))
        Left (IEx p) -> throw (TypeError "codeCollectionFromHash" $ show p)
        Left (SVMEx (s, _)) -> throw s
        Left (TCEx xs) -> throw (TypeError "codeCollectionFromHash" $ T.unpack (typeErrorToAnnotation xs))
