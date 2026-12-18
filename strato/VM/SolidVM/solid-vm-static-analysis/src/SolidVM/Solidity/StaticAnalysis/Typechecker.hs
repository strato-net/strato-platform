{-# LANGUAGE DeriveFunctor #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}

module SolidVM.Solidity.StaticAnalysis.Typechecker
  ( detector
  , detector'
  , Rules (..)
  , showType
  , expressionType
  , isIntegerLiteral
  , argumentOrigin
  )
where

import Control.Exception (throw)
import Control.Applicative ((<|>))
import Control.Arrow ((&&&))
import Control.Lens hiding (enum)
import Control.Monad (forM, guard, msum)
import Control.Monad.Reader
import Control.Monad.Trans.State
import Data.Bits (shiftR, xor, (.&.), (.|.))
import Data.Bool (bool)
import Data.Either (isRight)
import Data.Foldable (traverse_)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as M
import Data.Maybe (catMaybes, fromMaybe, isNothing, listToMaybe, mapMaybe)
import qualified Data.Set as S
import Data.Source
import Data.String (IsString, fromString)
import Data.Text (Text)
import Data.Traversable (for)
import qualified Data.Text as T
import SolidVM.Model.CodeCollection hiding (modifierContext)
import qualified SolidVM.Model.CodeCollection.Contract as Con
import SolidVM.Model.SolidString
import SolidVM.Model.Type (Type)
import qualified SolidVM.Model.Type as SVMType
import qualified SolidVM.Solidity.Parse.Fast.Types as Types
import SolidVM.Solidity.StaticAnalysis.Types
import Text.Read (readMaybe)
import Blockchain.VM.SolidException

emptyAnnotation :: SourceAnnotation Text
emptyAnnotation = (SourceAnnotation (initialPosition "") (initialPosition "") "")

isIntegerLiteral :: ExpressionF a -> Bool
isIntegerLiteral = \case
  NumberLiteral{} -> True
  InlineBoundsCheck _ _ _ e -> isIntegerLiteral e
  Unitary _ "-" e -> isIntegerLiteral e
  Binary _ operator a b | operator `elem` ["+", "-", "*", "/", "%", "**", "|", "&", "^", "<<", ">>"] ->
    isIntegerLiteral a && isIntegerLiteral b
  _ -> False

-- A negative constant requires int. If the sign is unknown both overloads
-- remain candidates. Never expand a power or left shift during type checking.
literalSign :: Expression -> Maybe Integer
literalSign (InlineBoundsCheck _ _ _ e) = literalSign e
literalSign (Unitary _ "-" e) = negate <$> literalSign e
literalSign (Binary _ "*" l r) = (*) <$> literalSign l <*> literalSign r
literalSign (Binary _ "<<" l r) | Just n <- constantInteger r, n >= 0 = literalSign l
literalSign (Binary _ "**" l r) = do
  base <- literalSign l
  power <- constantInteger r
  guard (power >= 0)
  pure $ if power == 0 then 1 else if odd power then base else abs base
literalSign e = signum <$> constantInteger e

constantInteger :: Expression -> Maybe Integer
constantInteger (NumberLiteral _ n unit) = Just $ n * case unit of
  Just Szabo -> 10 ^ (12 :: Int)
  Just Finney -> 10 ^ (15 :: Int)
  Just Ether -> 10 ^ (18 :: Int)
  _ -> 1
constantInteger (InlineBoundsCheck _ _ _ e) = constantInteger e
constantInteger (Unitary _ "-" e) = negate <$> constantInteger e
constantInteger (Binary _ operator l r) = do
  x <- constantInteger l
  y <- constantInteger r
  case operator of
    "+" -> Just (x + y)
    "-" -> Just (x - y)
    "*" -> Just (x * y)
    "/" | y /= 0 -> Just (x `div` y)
    "%" | y /= 0 -> Just (x `rem` y)
    "|" -> Just (x .|. y)
    "&" -> Just (x .&. y)
    "^" -> Just (xor x y)
    ">>" | y >= 0 -> Just (shiftR x (fromInteger $ min y $ toInteger (maxBound :: Int)))
    _ -> Nothing
constantInteger _ = Nothing

argumentOrigin :: (Expression -> Maybe Type) -> Expression -> SVMType.ArgumentOrigin
argumentOrigin _ e | isIntegerLiteral e =
  let sign = if literalSign e == Just (-1) then Just True else Nothing
  in SVMType.Declared (SVMType.Int sign Nothing)
argumentOrigin _ StringLiteral{} = SVMType.Literal
argumentOrigin _ HexaLiteral{} = SVMType.Literal
argumentOrigin _ ArrayExpression{} = SVMType.Literal
argumentOrigin _ (FunctionCall _ (Variable _ n) _) | Just t <- Types.builtin n = SVMType.Declared t
argumentOrigin infer e = case infer e of
  Just (SVMType.Int Nothing _) -> SVMType.FromValue
  Just SVMType.Variadic -> SVMType.FromValue
  Just t -> SVMType.Declared t
  Nothing -> SVMType.FromValue

expressionType :: CodeCollection -> Contract -> M.Map SolidString SVMType.Type -> Expression -> Maybe SVMType.Type
expressionType cc ct locals expression = concrete result
  where
    annotate annotation = annotation {_sourceAnnotationAnnotation = ""}
    environment = R (Rules False False False) (annotate <$> cc) (annotate <$> ct) Nothing Nothing Nothing
    variables = M.mapWithKey (\name typ -> VarDefEntry (Just typ) Nothing name emptyAnnotation) locals
    result = runReader (evalStateT (tcExpr $ annotate <$> expression) ((Nothing, variables) :| [])) environment
    concrete (Static typ _) = Just typ
    concrete (Mutable typ) = concrete typ
    concrete _ = Nothing

-- | What the checker is asked to enforce.
data Rules = Rules
  { isRunningTests :: Bool,
    -- | Two variables of different types cannot be assigned or compared. Off,
    -- that one mismatch goes unreported, as it did before
    -- 'Blockchain.Forks.isVariableTypeForkActive'.
    variablesKeepTypes :: Bool,
    typedHashes :: Bool
  }

data R = R
  { rules :: Rules,
    codeCollection :: Annotated CodeCollectionF,
    contract :: Annotated ContractF,
    function :: Maybe (Annotated FuncF),
    functName :: Maybe SolidString,
    modifier :: Maybe (Annotated ModifierF)
  }

type SSS = StateT (NonEmpty (Maybe Type', M.Map SolidString (Annotated VarDefEntryF))) (Reader R)

data TypeF' a
  = Top
      { topName :: (S.Set SolidString),
        topContext :: a
      }
  | Bottom (NonEmpty a)
  | Unit
      { unitContext :: a
      }
  | Static
      { staticType :: Type,
        staticContext :: a
      }
  | Mutable (TypeF' a)
  | Product
      { productTypes :: (TypeF' a, TypeF' a, [TypeF' a]),
        productContext :: a
      }
  | MultiVariate
      { multiVariateType :: (TypeF' a),
        multiVariateContext :: a
      }
  | Sum
      { sumTypes :: NonEmpty (TypeF' a)
      }
  | Function
      { functionArgType :: TypeF' a,
        functionReturnType :: TypeF' a,
        functionContext :: a,
        functionOverloads :: [TypeF' a],
        functionArgNames :: [Maybe SolidString],
        functionArrayGetter :: Bool
      }
  | Modifier
      { modifierArgs :: M.Map Text IndexedType,
        modifierSelector :: Text,
        modifierContents :: Maybe [StatementF a],
        modifierContext :: a
      }
  deriving (Eq, Show, Functor)

type Type' = Annotated TypeF'

withAnn :: Text -> Type' -> Type'
withAnn msg (Bottom x) = Bottom $ (msg <$) <$> x
withAnn _   t          = t

showType :: Type -> Text
showType (SVMType.Int s b) =
  (if fromMaybe False s then "" else "u")
    <> "int"
    <> (maybe "" (T.pack . show) b)
showType (SVMType.String _) = "string"
showType (SVMType.Bytes _ b) =
  "bytes"
    <> (maybe "" (T.pack . show) b)
showType SVMType.Decimal = "decimal"
showType SVMType.Bool = "bool"
showType (SVMType.Address _) = "address"
showType (SVMType.UnknownLabel s) = "label " <> labelToText s
showType (SVMType.Struct _ n) = "struct " <> labelToText n
showType (SVMType.UserDefined _ a) = showType a
showType (SVMType.Enum _ n _) = "enum " <> labelToText n
showType (SVMType.Error _ n) = "error " <> labelToText n
showType (SVMType.Array t l) =
  T.concat
    [ showType t,
      "[",
      maybe "" (T.pack . show) l,
      "]"
    ]
showType (SVMType.Contract n) = "contract " <> labelToText n
showType (SVMType.Mapping _ k v kn vn) =
  let p = maybe "" ((" " <>) . labelToText)
   in "mapping (" <> showType k <> (p kn) <> " => " <> (showType v) <> (p vn) <> ")"
showType SVMType.Variadic = "variadic"

showType' :: Type' -> Text
showType' (Top _ _) = "var"
showType' (Bottom _) = "bottom"
showType' (Unit _) = "()"
showType' (Static t _) = showType t
showType' (Mutable t) = showType' t
showType' (Product (t1,t2,ts) _) =
  T.concat
    [ "(",
      T.intercalate ", " $ showType' <$> (t1:t2:ts),
      ")"
    ]
showType' (Sum ts) =
  T.concat
    [ "(",
      T.intercalate " | " $ showType' <$> NE.toList ts,
      ")"
    ]
showType' (Function a r _ _ _ _) =
  T.concat
    [ "function "
    , case a of
        Unit{} -> showType' a
        Product{} -> showType' a
        Sum{} -> showType' a
        _ -> "(" <> showType' a <> ")"
    , case r of
        Unit{} -> ""
        _ -> " returns " <> case r of
          Product{} -> showType' r
          Sum{} -> showType' r
          _ -> "(" <> showType' r <> ")"
    ]
showType' (MultiVariate a _) =
  T.concat
    [ "(",
      showType' a,
      ")"
    ]
showType' (SolidVM.Solidity.StaticAnalysis.Typechecker.Modifier _ _ _ _) =
  T.empty

toType :: a -> [TypeF' a] -> TypeF' a
toType = toType' id

toType' :: (x -> TypeF' a) -> a -> [x] -> TypeF' a
toType' f x = \case
  [] -> Unit x
  [t] -> f t
  (a:b:c) -> Product (f a, f b, f <$> c) x

mutable :: Type' -> Type'
mutable b@Bottom{} = b
mutable m@Mutable{} = m
mutable m@(Product (t1,t2,ts) _) =
  let isMutable Mutable{} = True
      isMutable _ = False
   in if all isMutable (t1:t2:ts)
        then m
        else bottom $ "Cannot mutate immutable value" <$ context' m
mutable m@(Sum (t :| ts)) =
  let isMutable Mutable{} = True
      isMutable _ = False
   in case filter isMutable $ t:ts of
        [] -> bottom $ "Cannot mutate immutable value" <$ context' m
        (j:js) -> Sum $ j :| js
mutable t = bottom $ "Cannot mutate immutable value" <$ context' t

fromMutable :: Type' -> Type'
fromMutable (Mutable m)              = m
fromMutable (Product (t1, t2, ts) x) = Product (fromMutable t1, fromMutable t2, fromMutable <$> ts) x
fromMutable (MultiVariate t x)       = MultiVariate (fromMutable t) x
fromMutable (Sum ts)                 = Sum $ fromMutable <$> ts
fromMutable (Function a r x o ns g)  = Function (fromMutable a) (fromMutable r) x (fromMutable <$> o) ns g
fromMutable t                        = t

varDefsToType' :: SourceAnnotation Text -> Annotated VarDefEntryF -> SSS Type'
varDefsToType' x BlankEntry = pure $ topType' x
varDefsToType' _ VarDefEntry {..} = case vardefType of
  Nothing -> pure $ topType' vardefContext
  Just t -> case t of
    SVMType.UnknownLabel l -> do
      let ls = T.splitOn "." $ labelToText l
          embedMember f [] = f ""
          embedMember f [z] = f z
          embedMember f (z:zs) = embedMember (MemberAccess vardefContext (f z) . textToLabel) zs
      tcExpr (embedMember (Variable vardefContext . textToLabel) ls) >>= \case
        Bottom{} -> pure . bottom $ "Unknown type: " <> labelToText l <$ vardefContext
        Function _ r _ _ _ _ -> pure r
        t' -> pure t'
    _ -> pure . Mutable $ Static t vardefContext

lookupEnum :: SolidString -> SSS [SolidString]
lookupEnum name = do
  cc <- asks codeCollection
  c <- asks contract
  pure . maybe [] fst $ msum [(M.lookup name (_enums c)), (M.lookup name (_flEnums cc))]

lookupStruct :: SolidString -> SSS [(SolidString, Type)]
lookupStruct name = do
  cc <- asks codeCollection
  c <- asks contract
  -- Search current contract, file-level, then all contracts (for nested structs in libraries)
  let allContractStructs = msum [M.lookup name (_structs c') | c' <- M.elems (_contracts cc)]
  let str = fromMaybe [] $ msum [(M.lookup name (_structs c)), (M.lookup name (_flStructs cc)), allContractStructs]
  pure $ f <$> str
  where
    f (t, ft, _) = (t, fieldTypeType ft)

lookupError :: SolidString -> SSS [(SolidString, Type)]
lookupError name = do
  cc <- asks codeCollection
  c <- asks contract
  let err = fromMaybe [] $ msum [(M.lookup name (_errors c)), (M.lookup name (_flErrors cc))]
  pure $ f <$> err
  where
    f (t, ft, _) = (t, indexedTypeType ft)

functionType :: a -> FuncF a -> TypeF' a
functionType x f =
  let ind a = Static (indexedTypeType $ snd a) x
      fArgs = toType' ind x $ _funcArgs f
      fRets = toType' ind x $ _funcVals f
      fArgNames = fst <$> _funcArgs f
      overloads = functionType x <$> _funcOverload f
   in Function fArgs fRets x overloads fArgNames False

modifierType :: a -> ModifierF a -> TypeF' a
modifierType x f =
  let ind a = Static (indexedTypeType $ snd a) x
      fArgs = toType' ind x $ _modifierArgs f
      fRets = Unit x
      fArgNames = Just . textToLabel . fst <$> _modifierArgs f
   in Function fArgs fRets x [] fArgNames False

eventType :: a -> EventF a -> TypeF' a
eventType x f =
  let ind a = Static (indexedTypeType $ _eventLogType a) x
      fArgs = toType' ind x $ _eventLogs f
      fRets = Unit x
      fArgNames = Just . textToLabel . _eventLogName <$> _eventLogs f
   in Function fArgs fRets x [] fArgNames False

filterFuncs :: SourceAnnotation Text -> SolidString -> Annotated FuncF -> [Visibility] -> Type'
filterFuncs x name f visibilities = case f ^. funcVisibility of
  Just v | v `elem` visibilities ->
    bottom $ "cannot access function " <> labelToText name <> " because it is marked as " <> tShowVisibility v <$ x
  _ -> functionType x $ ("" <$) <$> f

getParentsAnnotated :: Annotated CodeCollectionF -> Annotated ContractF -> Maybe [Annotated ContractF]
getParentsAnnotated cc c = either (const Nothing) (Just . map (fmap . fmap $ const "")) $
  getParents ((fmap $ const ()) <$> cc) ((fmap $ const ()) <$> c)

recursively :: SourceAnnotation Text -> SSS Type' -> SSS Type'
recursively ctx f = go
  where
    go = f >>= \case
      b@Bottom{} -> do
        c <- asks contract
        t' <- pickType' ctx <$> traverse recurse (c ^. parents)
        case t' of
          Bottom{} -> pure b
          t -> pure t
      t -> pure t
    recurse parentName = do
      cc <- asks codeCollection
      case M.lookup parentName $ cc ^. contracts of
        Nothing -> pure . bottom $ "Could not find parent contract " <> labelToText parentName <$ ctx
        Just c' -> local (\r -> r {contract = c'}) go

lookupContractFunction :: SourceAnnotation Text -> SolidString -> SolidString -> SSS Type'
lookupContractFunction x cName fName = do
  cc@CodeCollection {..} <- asks codeCollection
  ctract <- asks contract
  -- Check if cName is the current contract or an ancestor (for inherited access)
  let isInherited = cName == ctract ^. contractName || 
                    cName `elem` maybe [] (map _contractName) (getParentsAnnotated cc ctract)
  case M.lookup cName _contracts of
    Nothing -> pure . bottom $ ("Unknown contract: " <> labelToText cName) <$ x
    Just c' -> local (\r -> r {contract = c'}) . recursively x $ do
      c <- asks contract
      case M.lookup fName (_functions c) of
        Nothing -> case M.lookup fName (_constants c) of
          Nothing -> case M.lookup fName (_storageDefs c) of
            Nothing -> case M.lookup fName (_structs c) of
              Nothing ->
                pure . bottom $
                  ( T.concat
                      [ "Unknown contract function: ",
                        labelToText cName,
                        ".",
                        labelToText fName
                      ]
                  )
                    <$ x
              Just fields ->
                let ftt (_,t,y) = Static (fieldTypeType t) y
                    fArgs = toType' ftt x fields
                    fRets = Static (SVMType.Struct Nothing fName) x
                 in pure $ Function fArgs fRets x [] [] False
            Just VariableDecl {..} -> case _varVisibility of
              Just Public
                -- If accessing from within inheritance hierarchy, return mutable storage
                | isInherited -> pure . Mutable $ Static _varType x
                -- Otherwise return getter for external access
                | otherwise -> constructGetterType x _varType
              -- Also allow internal storage vars to be accessed (returns mutable for assignment)
              Just Internal -> pure . Mutable $ Static _varType x
              Nothing -> pure . Mutable $ Static _varType x  -- default visibility is internal
              _ -> pure . bottom $
                    ( T.concat
                        [ "Unknown contract function: ",
                          labelToText cName,
                          ".",
                          labelToText fName
                        ]
                    )
                      <$ x
          Just ConstantDecl {..} -> pure $ Static _constType x
        Just f -> pure . filterFuncs x fName f $
          case filter (\(Using n _ _ _) -> n == cName) $ ctract ^. usings ++ cc ^. flUsings of
            [] -> case c ^. contractType of
              LibraryType -> [Private]  -- Library internal functions are callable directly
              _ | isInherited -> [Private]  -- Inherited internal functions are accessible
              _ -> [Internal, Private]
            _ -> []

  where
    constructGetterType :: SourceAnnotation Text -> SVMType.Type -> SSS Type'
    constructGetterType y (SVMType.Array t _) = constructGetterType y t >>= \case
      Function args rets ctx w j f ->
        let baseType = Static (SVMType.Int (Just False) (Just 32)) y
            args' = case args of
              Unit{} -> baseType
              Static{} -> Product (baseType, args, []) y 
              Product (a1, a2, as) x' -> Product (baseType, a1, a2:as) x'
              _ -> bottom $ "Failed to construct type for contract array getter. This is probably a SolidVM typechecker bug" <$ y
         in pure $ Function args' rets ctx w j f
      _ -> pure . bottom $ "Failed to construct type for contract array getter. This is probably a SolidVM typechecker bug" <$ y
    constructGetterType y (SVMType.Mapping _ k v _ _) = constructGetterType y v >>= \case
      Function args rets ctx w j f ->
        let baseType = Static k y
            args' = case args of
              Unit{} -> baseType
              Static{} -> Product (baseType, args, []) y 
              Product (a1, a2, as) x' -> Product (baseType, a1, a2:as) x'
              _ -> bottom $ "Failed to construct type for contract mapping getter. This is probably a SolidVM typechecker bug" <$ y
         in pure $ Function args' rets ctx w j f
      _ -> pure . bottom $ "Failed to construct type for contract mapping getter. This is probably a SolidVM typechecker bug" <$ y
    constructGetterType y (SVMType.Struct _ s) = do
      fields <- lookupStruct s
      let rets = catMaybes $ (\(_, t) -> case t of
              SVMType.Error{} -> Nothing
              SVMType.Array{} -> Nothing
              SVMType.Mapping{} -> Nothing
              _ -> Just t
            ) <$> fields
          static = flip Static y
          rets' = toType' static y rets
      pure $ Function (Unit y) rets' y [] [] False
    constructGetterType y t@(SVMType.UnknownLabel s) = lookupStruct s >>= \case
      [] -> pure $ Function (Unit y) (Static t y) y [] [] False
      _ -> constructGetterType y (SVMType.Struct Nothing s)
    constructGetterType y t = pure $ Function (Unit y) (Static t y) y [] [] False

productType' :: SourceAnnotation Text -> [Type'] -> Type'
productType' x [] = Unit x
productType' _ [t] = t
productType' x ts@(t1:t2:t3) = case reduceType' x ts of
  Bottom es -> Bottom es
  _ -> Product (t1,t2,t3) x

apply' :: Type' -> Type' -> [Type'] -> Type' -> Maybe [SolidString] -> [Maybe SolidString] -> Bool -> SSS Type'
apply' funcArgTypes funcValTypes overloads args argNames funcArgNames functionArrayGetter = do
  let reorderedArgs = case argNames of
        Nothing -> args
        Just a ->
          let pTypes = case args of
                Unit{} -> []
                Product (t1,t2,ts) _ -> (t1:t2:ts)
                _ -> [args]
              zipped = M.fromList $ zip a pTypes
              missing = bottom $ "Argument name does not exist" <$ context' args
              newOrder =
                map
                  ( \case
                      Nothing -> missing
                      Just x -> case M.lookup x zipped of
                        Nothing -> missing
                        Just y -> y
                  )
                  funcArgNames
           in toType (context' args) newOrder
  p <- case argNames of
    Nothing -> typecheck funcArgTypes args
    _ -> typecheck funcArgTypes reorderedArgs
  let lengthOfArgs = case args of
                       (Unit _) -> 0
                       (Product (_,_,a) _) -> 2 + length a
                       _ -> 1
      arrayLayer = case funcValTypes of
                     (Static a@(SVMType.Array _ _) x) -> flip Static x $ loop lengthOfArgs a
                     _ -> funcValTypes
      funcValTypes' = case (functionArrayGetter, funcArgTypes, funcValTypes) of
                        (True, (Product (Static (SVMType.Int _ _) _, Static (SVMType.Variadic) _, []) _), (Static (SVMType.Array _ _) _)) -> arrayLayer
                        _ -> funcValTypes
  case (p, funcValTypes') of
    (Bottom es, Bottom ess) -> pure $ Bottom (es <> ess)
    (Bottom es, _) -> case overloads of
      [] -> pure $ Bottom es
      (x : xs) -> apply' (functionArgType x) (functionReturnType x) xs args argNames (functionArgNames x) functionArrayGetter
    _ -> pure $ funcValTypes'
  where
    loop count (SVMType.Array t _) =
      if count == 0
        then t
        else loop (count - 1) t
    loop 0 b = b
    loop _ _ = error "trying to access an index outside of range"

apply :: Type' -> Type' -> Maybe [SolidString] -> SSS Type'
apply (Bottom es) (Bottom ess) _ = pure $ Bottom (es <> ess)
apply (Bottom es) _ _ = pure $ Bottom es
apply _ (Bottom ess) _ = pure $ Bottom ess
apply (Function funcArgTypes funcValTypes _ overloads funcArgNames functionArrayGetter) args argNames = apply' funcArgTypes funcValTypes overloads args argNames funcArgNames functionArrayGetter
apply (Top ts x) _ _ = pure $ Top ts x
apply (Sum types@(t :| _)) args argList =
  let isFunction (Function _ _ _ _ _ _) = True
      isFunction (Top _ _) = True
      isFunction _ = False
   in pickType' (context' t) <$> traverse (\x -> apply x args argList) (filter isFunction $ NE.toList types)
apply x y z = pure . bottom $ (T.pack $ "trying to apply function to a non-function type: " ++ show x ++ ", " ++ show y ++ ", " ++ show z) <$ context' x

bottom :: a -> TypeF' a
bottom a = Bottom $ a :| []

unlessBottom :: TypeF' a -> (TypeF' a -> TypeF' a) -> TypeF' a
unlessBottom (Bottom e) _ = Bottom e
unlessBottom t' f = f t'

intType' :: SourceAnnotation Text -> Type'
intType' = Static (SVMType.Int Nothing Nothing)

decimalType' :: SourceAnnotation Text -> Type'
decimalType' = Static SVMType.Decimal

stringType' :: SourceAnnotation Text -> Type'
stringType' = Static (SVMType.String Nothing)

bytesType' :: SourceAnnotation Text -> Type'
bytesType' = Static (SVMType.Bytes Nothing Nothing)

boolType' :: SourceAnnotation Text -> Type'
boolType' = Static SVMType.Bool

addressType' :: SourceAnnotation Text -> Type'
addressType' = Static $ SVMType.Address False

enumType' :: SourceAnnotation Text -> Type'
enumType' = Static (SVMType.Enum Nothing "" Nothing)

contractType' :: SourceAnnotation Text -> Type'
contractType' = Static (SVMType.Contract "")

certType' :: SourceAnnotation Text -> Type'
certType' x = Static (SVMType.Mapping Nothing (SVMType.String Nothing) (SVMType.String Nothing) Nothing Nothing) x

topType' :: SourceAnnotation Text -> Type'
topType' = Top S.empty

-- arrayType' :: SourceAnnotation Text -> Type'
-- arrayType' x = Static (SVMType.Array (SVMType.UnknownLabel "*") Nothing) x

sumType' :: Type' -> Type' -> Type'
sumType' (Sum t1) (Sum t2) = Sum (t1 <> t2)
sumType' (Sum t1) t2 = Sum (t1 <> (t2 :| []))
sumType' t1 (Sum t2) = Sum ((t1 :| []) <> t2)
sumType' t1 t2 = Sum (t1 :| [t2])

sumType :: [Type'] -> Type'
sumType = foldr1 sumType'

pickType' :: SourceAnnotation Text -> [Type'] -> Type'
pickType' x [] = bottom x
pickType' _ [t] = t
pickType' x (t : ts) = case t of
  Bottom es -> case pickType' x ts of
    Bottom ess -> Bottom (es <> ess)
    t' -> t'
  _ -> t

reduceType' :: SourceAnnotation Text -> [Type'] -> Type'
reduceType' x [] = Unit x
reduceType' _ [t] = t
reduceType' x (t : ts) = case (t, reduceType' x ts) of
  (Bottom es, Bottom ess) -> Bottom (es <> ess)
  (_, Bottom ess) -> Bottom ess
  _ -> t

context' :: TypeF' a -> a
context' Top {..} = topContext
context' (Bottom (e :| _)) = e
context' (Unit x) = x
context' Static {..} = staticContext
context' (Mutable t) = context' t
context' Product {..} = productContext
context' Function {..} = functionContext
context' (Sum (a :| _)) = context' a
context' MultiVariate {..} = multiVariateContext
context' (SolidVM.Solidity.StaticAnalysis.Typechecker.Modifier _ _ _ a) = a

typecheck' :: Monad m => Rules -> (SourceAnnotation Text -> SolidString -> Type -> m Type') -> Type' -> Type' -> m Type'
typecheck' opts unify r1 r2 = case (r1, r2) of
  (Bottom e1, Bottom e2) -> pure $ Bottom (e1 <> e2)
  (Bottom e, _) -> pure $ Bottom e
  (_, Bottom e) -> pure $ Bottom e
  (Top n1 _, Top n2 x) -> pure $ Top (n1 <> n2) x
  (Top names _, m@(Static t x)) -> reduceType' x . (m :) <$> traverse (\n -> unify x n t) (S.toList names)
  (m@(Static t x), Top names _) -> m <$ reduceType' x . (m :) <$> traverse (\n -> unify x n t) (S.toList names)
  (Top _ _, m) -> pure m
  (m, Top _ _) -> pure m
  (Mutable t1, Mutable t2) -> typecheck' opts unify t1 t2 <&> \case
    b@Bottom{} | variablesKeepTypes opts -> b
    t -> Mutable t
  (Mutable t1, t2) -> typecheck' opts unify t1 t2
  (t1, Mutable t2) -> typecheck' opts unify t1 t2
  (t1, Sum t2) -> pickType' (context' t1) <$> traverse (typecheck' opts unify t1) (NE.toList t2)
  (Sum t1, t2) -> pickType' (context' t2) <$> traverse (flip (typecheck' opts unify) t2) (NE.toList t1)
  (Static (SVMType.String _) _, Static (SVMType.Bytes _ (Just 32)) x) | typedHashes opts ->
    pure $ bottom $ "Expected string, got bytes32" <$ x
  (Static (SVMType.Bytes _ (Just 32)) _, Static (SVMType.String _) x) | typedHashes opts ->
    pure $ bottom $ "Expected bytes32, got string" <$ x
  (Static t1 _, Static t2 x) -> pure $ case typecheckStatic t1 t2 of
    Left msg -> bottom $ msg <$ x
    Right t -> Static t x
  (a, Static SVMType.Variadic _) -> pure a
  (Static SVMType.Variadic _, b) -> pure b
  (Product (a,b,c) x, Product (d,e,f) _) -> typecheckProduct opts unify x (a:b:c) (d:e:f)
  (MultiVariate a _, MultiVariate b _) -> typecheck' opts unify a b
  (MultiVariate a _, Product (x1,x2,xs) x) -> typecheckProduct opts unify x (replicate (2 + length xs) a) (x1:x2:xs)
  (Product (x1,x2,xs) x, MultiVariate a _) -> typecheckProduct opts unify x (x1:x2:xs) (replicate (2 + length xs) a)
  (MultiVariate a _, b) -> typecheck' opts unify a b
  (a, MultiVariate b _) -> typecheck' opts unify a b
  (Product (a,b,c) x, d) -> typecheckProduct opts unify x (a:b:c) [d]
  (a, Product (b,c,d) x) -> typecheckProduct opts unify x [a] (b:c:d)
  (Function a1 v1 x _ _ _, Function a2 v2 _ _ _ _) -> do
    a <- typecheck' opts unify a1 a2
    v <- typecheck' opts unify v1 v2
    pure $ case (a, v) of
      (Bottom es, Bottom ess) -> Bottom (es <> ess)
      (Bottom es, _) -> Bottom es
      (_, Bottom ess) -> Bottom ess
      _ -> Function a v x [] [] False
  (Unit x, Unit _) -> pure $ Unit x
  (a, b) ->
    pure . bottom $
      ( T.concat
          [ "could not match types ",
            showType' a,
            " and ",
            showType' b,
            "."
          ]
      )
        <$ context' a

typecheck :: Type' -> Type' -> SSS Type'
typecheck a b = do
  opts <- asks rules
  typecheck' opts setVarType' a b

(~>) :: Type' -> SSS Type' -> SSS Type'
a ~> b = b >>= typecheck a

infixr 6 ~>

(<~>) :: SSS Type' -> SSS Type' -> SSS Type'
ma <~> mb = do
  a <- ma
  b <- mb
  typecheck a b

infixr 6 <~>

(!>) :: SSS Type' -> SSS Type' -> SSS Type'
ma !> mb = do
  a <- ma
  b <- mb
  pure $ const' b a

infixl 5 !>

typecheckProduct :: Monad m => Rules -> (SourceAnnotation Text -> SolidString -> Type -> m Type') -> SourceAnnotation Text -> [Type'] -> [Type'] -> m Type'
typecheckProduct opts unify c t1 t2 = typecheckProduct' t1 t2
  where
    p1 = toType c t1
    p2 = toType c t2
    typecheckProduct' a [Static SVMType.Variadic _] = pure $ toType c a
    typecheckProduct' [Static SVMType.Variadic _] b = pure $ toType c b
    typecheckProduct' [] [] = pure $ Unit c
    typecheckProduct' [] _ =
      pure . bottom $
        ( T.concat
            [ "arities do not match. Expected ",
              showType' p1,
              ", but got ",
              showType' p2,
              "."
            ]
        )
          <$ c
    typecheckProduct' _ [] =
      pure . bottom $
        ( T.concat
            [ "arities do not match. Expected ",
              showType' p1,
              ", but got ",
              showType' p2,
              "."
            ]
        )
          <$ c
    typecheckProduct' (x : xs) (y : ys) = do
      t <- typecheck' opts unify x y
      ts <- typecheckProduct' xs ys
      pure $ case (t, ts) of
        (Bottom es, Bottom ess) -> Bottom (es <> ess)
        (Bottom es, _) -> Bottom es
        (_, Bottom es) -> Bottom es
        (t', Unit _) -> t'
        (t', Product (ts1,ts2,ts') ctx) -> Product (t', ts1, ts2 : ts') ctx
        (t', u') -> Product (t', u', []) c

string' :: (Eq a, IsString a) => [a] -> a
string' [] = fromString ""
string' ("" : as) = string' as
string' (a : _) = a

theLastPartOf :: SolidString -> Text
theLastPartOf = unsafeHead . reverse . T.splitOn "." . labelToText
  where unsafeHead [] = error "Data.Text.splitOn returned an empty list. This should not be possible"
        unsafeHead (x:_) = x

typecheckStatic :: Type -> Type -> Either Text Type
typecheckStatic (SVMType.Int s1 b1) (SVMType.Int s2 b2) =
  case (s1, s2) of
    (Just a, Just b) | a /= b -> Left "Mismatched signedness between integer values"
    -- Allow implicit widening: take the larger of the two lengths
    _ -> Right $ SVMType.Int (s1 <|> s2) (max <$> b1 <*> b2 <|> b1 <|> b2)
typecheckStatic (SVMType.String d1) (SVMType.String d2) =
  case (d1, d2) of
    (Just a, Just b) | a /= b -> Left "Mismatched dynamicity between string values"
    _ -> Right $ SVMType.String (d1 <|> d2)
typecheckStatic (SVMType.Bytes d1 b1) (SVMType.Bytes d2 b2) =
  case (d1, d2) of
    (Just a, Just b) | a /= b -> Left "Mismatched dynamicity between bytes values"
    _ -> case (b1, b2) of
      (Just a, Just b) | a /= b -> Left "Mismatched length between bytes values"
      _ -> Right $ SVMType.Bytes (d1 <|> d2) (b1 <|> b2)
-- Allow string <-> bytes32 compatibility for keccak256 return values (SolidVM historical behavior)
typecheckStatic (SVMType.String _) (SVMType.Bytes _ (Just 32)) = Right $ SVMType.String Nothing
typecheckStatic (SVMType.Bytes _ (Just 32)) (SVMType.String _) = Right $ SVMType.Bytes Nothing (Just 32)
typecheckStatic SVMType.Decimal SVMType.Decimal = Right $ SVMType.Decimal
typecheckStatic SVMType.Bool SVMType.Bool = Right SVMType.Bool
typecheckStatic (SVMType.Address a) (SVMType.Address b) = Right $ SVMType.Address (a && b)
typecheckStatic (SVMType.UnknownLabel a') (SVMType.UnknownLabel b') = case (theLastPartOf a', theLastPartOf b') of
  (a, b) -> if a == b || a == "" || b == ""
    then Right (SVMType.UnknownLabel (string' [a', b']))
    else
      Left $
        "Type mismatch: labels "
          <> a
          <> " and "
          <> b
          <> " do not match."
typecheckStatic (SVMType.UnknownLabel a) b@SVMType.Struct {} =
  typecheckStatic (SVMType.Struct Nothing a) b
typecheckStatic a@SVMType.Struct {} (SVMType.UnknownLabel b) =
  typecheckStatic a (SVMType.Struct Nothing b)
typecheckStatic (SVMType.Struct b1 t1') (SVMType.Struct b2 t2') =
  case (b1, b2) of
    (Just a, Just b) | a /= b -> Left "Mismatched byte sizes between struct types"
    _ -> case (theLastPartOf t1', theLastPartOf t2') of
      (t1,t2) -> if t1 == t2 || t1 == "" || t2 == ""
        then Right $ SVMType.Struct (b1 <|> b2) (string' [t1', t2'])
        else
          Left $
            "Type mismatch between struct values: "
              <> t1
              <> " and "
              <> t2
              <> " do not match."
typecheckStatic (SVMType.UnknownLabel a) b@SVMType.Enum {} =
  typecheckStatic (SVMType.Enum Nothing a Nothing) b
typecheckStatic a@SVMType.Enum {} (SVMType.UnknownLabel b) =
  typecheckStatic a (SVMType.Enum Nothing b Nothing)
typecheckStatic (SVMType.Enum b1 t1 n1) (SVMType.Enum b2 t2 n2) =
  case (b1, b2) of
    (Just a, Just b) | a /= b -> Left "Mismatched byte sizes between enum types"
    _ -> case (n1, n2) of
      (Just a, Just b) | a /= b -> Left "Mismatched names between enum types"
      _ ->
        if t1 == t2 || t1 == "" || t2 == ""
          then Right $ SVMType.Enum (b1 <|> b2) (string' [t1, t2]) (n1 <|> n2)
          else
            Left $
              "Type mismatch between enum values: "
                <> labelToText t1
                <> " and "
                <> labelToText t2
                <> " do not match."
typecheckStatic (SVMType.Array t1 l1) (SVMType.Array t2 l2) = do
  e <- case t1 of
    SVMType.UnknownLabel "*" -> pure t2
    _ -> case t2 of
      SVMType.UnknownLabel "*" -> pure t1
      _ -> typecheckStatic t1 t2
  case (l1, l2) of
    (Just a, Just b) | a /= b -> Left "Mismatched length between array values"
    _ -> Right $ SVMType.Array e (l1 <|> l2)
typecheckStatic (SVMType.UnknownLabel a) b@SVMType.Contract {} =
  typecheckStatic (SVMType.Contract a) b
typecheckStatic a@SVMType.Contract {} (SVMType.UnknownLabel b) =
  typecheckStatic a (SVMType.Contract b)
typecheckStatic (SVMType.Contract a) (SVMType.Contract b) =
  if a == b || a == "" || b == ""
    then Right (SVMType.Contract $ string' [a, b])
    else
      Left $
        "Type mismatch: contracts "
          <> labelToText a
          <> " and "
          <> labelToText b
          <> " do not match."
typecheckStatic (SVMType.Mapping d1 k1 v1 kn vn) (SVMType.Mapping d2 k2 v2 _ _) = do
  k <- typecheckStatic k1 k2
  v <- typecheckStatic v1 v2
  case (d1, d2) of
    (Just a, Just b) | a /= b -> Left "Mismatched dynamicity between mapping values"
    _ -> Right $ SVMType.Mapping (d1 <|> d2) k v kn vn
typecheckStatic (SVMType.UserDefined alias1 a) (SVMType.UserDefined alias2 b) =
  if alias1 == alias2
    then typecheckStatic a b
    else
      Left $
        "Type mismatch Test1: "
          <> showType (SVMType.UserDefined alias1 a)
          <> " and "
          <> showType (SVMType.UserDefined alias2 b)
          <> " do not match."
typecheckStatic (SVMType.UserDefined a c) b =
  Left $
    "Type mismatch: "
      <> showType (SVMType.UserDefined a c)
      <> " and "
      <> showType b
      <> " do not match."
typecheckStatic _ (SVMType.UserDefined _ _) = Left "Type mismatch"
typecheckStatic _ SVMType.Variadic = Right SVMType.Variadic
typecheckStatic SVMType.Variadic _ = Right SVMType.Variadic
typecheckStatic t1 t2 =
  Left $
    "Type mismatch: "
      <> showType t1
      <> " and "
      <> showType t2
      <> " do not match."

typecheckIndex :: Type' -> Type' -> SSS Type'
typecheckIndex (Bottom es) (Bottom ess) = pure $ Bottom (es <> ess)
typecheckIndex (Bottom es) _ = pure $ Bottom es
typecheckIndex _ (Bottom es) = pure $ Bottom es
typecheckIndex (Static (SVMType.Array t _) x) i = i ~> (pure $ intType' x) !> pure (Static t x)
typecheckIndex (Static SVMType.Variadic x) i = i ~> (pure $ intType' x) !> pure (topType' x)
typecheckIndex (Static (SVMType.Bytes _ _) x) i = i ~> (pure $ intType' x) !> pure (intType' x)
typecheckIndex (Static (SVMType.Mapping _ k v _ _) x) i = do
  t <- typecheck (Static k x) i
  pure $ case t of
    Bottom es -> Bottom es
    _ -> Static v x
typecheckIndex (Mutable t1) t2 = do
  t <- typecheckIndex t1 t2
  pure $ case t of
    Static{} -> Mutable t
    Top{} -> Mutable t
    _ -> t
typecheckIndex x y =
  pure . bottom $
    ( T.concat
        [ "Mismatched index type: trying to lookup index of type ",
          showType' y,
          " from type ",
          showType' x,
          "."
        ]
    )
      <$ (context' x <> context' y)

typecheckMember :: Type' -> SolidString -> SSS Type'
typecheckMember (Bottom es) _ = pure $ Bottom es
typecheckMember (Sum ts'@(t :| _)) n = pickType' (context' t) <$> traverse (flip typecheckMember n) (NE.toList ts')
typecheckMember (Mutable t) member = do
  t' <- typecheckMember t member
  pure $ case t' of
    Static{} -> Mutable t'
    Top{} -> Mutable t'
    _ -> t'
typecheckMember (Static (SVMType.Array _ _) x) "length" = pure . Mutable $ Static (SVMType.Int (Just False) Nothing) x
typecheckMember (Static (SVMType.Array t _) x) "push" = pure . Sum $ Function (Static t x) (Unit x) x [] [] False
                                                                  :| [Function (Unit x) (Unit x) x [] [] False]
typecheckMember (Static (SVMType.Array _ _) x) n = pure . bottom $ ("Unknown member of SVMType.Array: " <> labelToText n) <$ x
typecheckMember (Static (SVMType.String _) x) "length" = pure $ Static (SVMType.Int (Just False) Nothing) x
typecheckMember (Static (SVMType.Bytes _ _) x) "length" = pure $ Static (SVMType.Int (Just False) Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "Util") x) "bytes32ToString" = pure $ Function (Static (SVMType.Bytes Nothing (Just 32)) x) (Static (SVMType.String Nothing) x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "Util") x) "b32" = pure $ Function (Static (SVMType.Bytes Nothing (Just 32)) x) (Static (SVMType.Bytes Nothing (Just 32)) x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "string") x) "concat" = pure $ Function (stringConcatArgs x) (Static (SVMType.String Nothing) x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "msg") x) "sender" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.UnknownLabel "msg") x) "data" = pure $ Static SVMType.Variadic x
typecheckMember (Static (SVMType.UnknownLabel "msg") x) "sig" = pure $ stringType' x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "origin" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "username" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "organization" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "group" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "organizationalUnit" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "tx") x) "certificate" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "timestamp" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "number" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "coinbase" = pure $ Static (SVMType.Address True) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "difficulty" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "gaslimit" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "chainid" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "proposer" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "prevProposer" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "prevIntendedProposer" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.UnknownLabel "block") x) "prevRound" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.UnknownLabel "abi") x) "encode" = pure $ Function (Static SVMType.Variadic x) (bytesType' x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "abi") x) "encodePacked" = pure $ Function (Static SVMType.Variadic x) (bytesType' x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "abi") x) "decode" = pure $ Function (bytesType' x) (Static SVMType.Variadic x) x [] [] False
typecheckMember (Static (SVMType.UnknownLabel "type") x) "name" = pure $ (Static (SVMType.String Nothing) x)
typecheckMember (Static (SVMType.UnknownLabel "type") x) "creationCode" = pure $ (Static (SVMType.String Nothing) x)
typecheckMember (Static (SVMType.UnknownLabel "type") x) "runtimeCode" = pure $ (Static (SVMType.String Nothing) x)
--typecheckMember (Static (SVMType.UnknownLabel "type") x) "min"         = pure $  (Static (SVMType.Int Nothing Nothing) x) --Implement for next ticket
--typecheckMember (Static (SVMType.UnknownLabel "type") x) "max"         = pure $  (Static (SVMType.Int Nothing Nothing) x)

typecheckMember (Static (SVMType.UnknownLabel "super") x) method = do
  ctract <- asks contract
  cc <- asks codeCollection
  mf <- asks functName
  pure $ case getParentsAnnotated cc ctract of
    Nothing -> bottom $ "Contract has missing parents" <$ x
    Just parents' -> case filter (elem method . M.keys . _functions) parents' of
      [] -> bottom $ "cannot use super without a parent contract" <$ x
      ps -> case M.lookup method . _functions $ last ps of
        Nothing -> bottom $ ("super does not have a function called " <> labelToText method) <$ x
        Just f -> filterFuncs x method f $ Private
          : (bool [External] [] $ maybe False (== method) mf)
typecheckMember (Static e@(SVMType.Enum _ enum mNames) x) n = do
  names <- case mNames of
    Just names -> pure names
    Nothing -> lookupEnum enum
  pure $
    if n `elem` names
      then Mutable $ Static e x
      else
        bottom $
          ( T.concat
              [ "Missing enum element: ",
                labelToText n,
                " is not an element of ",
                labelToText enum
              ]
          )
            <$ x

-- Function: argType, returnType, contextType
-- Static: argType, ContextType
typecheckMember (Static (SVMType.Address _) x) "creator" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.Address _) x) "root" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.Struct _ struct) x) n = do
  names <- M.fromList <$> lookupStruct struct
  pure $ case M.lookup n names of
    Just t -> Mutable $ Static t x
    Nothing ->
      bottom $
        ( T.concat
            [ "Missing struct element: ",
              labelToText n,
              " is not a field of ",
              labelToText struct
            ]
        )
          <$ x
-- I'm intentionally leaving out send and transfer for Contract types, since we don't have a payable flag for them yet
typecheckMember (Static (SVMType.Contract _) x) "nonce" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.Contract _) x) "balance" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.Contract _) x) "code" =
  pure . Sum $
    (Static (SVMType.String Nothing) x)
      :| [ Function
             (Sum $ (Unit x) :| [Static (SVMType.String Nothing) x])
             (Static (SVMType.String Nothing) x)
             x
             []
             []
             False
         ]
-- Sum $ (Unit x) :| [(Static (SVMType.Bytes Nothing Nothing) x), (Function (Static (SVMType.String Nothing) x) (Static (SVMType.String Nothing) x) x)]
-- typecheckMember (Static (SVMType.Contract _) x) "searchcode" = pure $ Function (Static (SVMType.String Nothing) x) (Static (SVMType.String Nothing) x) x
typecheckMember (Static (SVMType.Contract _) x) "codehash" = pure $ Static (SVMType.String Nothing) x
typecheckMember (Static (SVMType.Contract _) x) "chainId" = pure $ Static (SVMType.Int Nothing Nothing) x
typecheckMember (Static (SVMType.Contract _) x) "root" = pure $ Static (SVMType.Address False) x
typecheckMember (Static (SVMType.Contract c) x) n = lookupContractFunction x c n
typecheckMember (Static (SVMType.UnknownLabel c) x) n = do
  e <- typecheckMember (Static (SVMType.Enum Nothing c Nothing) x) n
  case e of
    Bottom _ -> do
      s <- typecheckMember (Static (SVMType.Struct Nothing c) x) n
      case s of
        Bottom _ -> do
          f <- typecheckMember (Static (SVMType.Contract c) x) n
          case f of
            Bottom (f' NE.:| _) ->
              pure . bottom $
                ( T.concat
                    [ "Missing label ",
                      labelToText c,
                      " ",
                      showTextAnnotation f'
                    ]
                )
                  <$ x
            t -> pure t
        t -> pure t
    t -> pure t
typecheckMember t@(Static svmType x) n = do
  let unknownMember = pure . bottom $ ("Unknown member: " <> showType svmType <> "." <> labelToText n) <$ x
  c <- asks contract
  cc <- asks codeCollection
  case filter (\(Using _ t' _ _) -> maybe True (isRight . typecheckStatic svmType) t') $ c ^. usings ++ cc ^. flUsings of
    [] -> unknownMember
    us -> do
      results <- forM us $ \(Using c' _ _ _) -> do
        ~CodeCollection {..} <- asks codeCollection
        case M.lookup c' _contracts of
          Nothing -> unknownMember
          Just c'' -> do
            r <- ask
            s <- get
            let fType' = flip runReader r {contract = c''} . flip evalStateT s $ getVarTypeByName' n x
            case fType' of
              Function as' rs x'' ovs names _ -> case as' of
                Static _ x' -> typecheck as' t !> (pure $ Function (Unit x') rs x'' ovs names False)
                Product (a1,a2,[]) _ -> typecheck a1 t !> (pure $ Function a2 rs x'' ovs names False)
                Product (a1,a2,(a3:as)) x' -> typecheck a1 t !> (pure $ Function (Product (a2,a3,as) x') rs x'' ovs names False)
                _ -> unknownMember
              _ -> unknownMember
      pure $ pickType' x results
typecheckMember x n = pure . bottom $ ("Unknown member: " <> showType' x <> "." <> labelToText n) <$ context' x

typecheckFuncs :: SourceAnnotation Text -> Annotated FuncF -> Annotated FuncF -> Type'
typecheckFuncs x f g = runIdentity $ typecheck' (Rules False True False) ignoreTops (functionType x f) (functionType x g)

getConstructorType' :: MonadReader R m => SourceAnnotation Text -> SolidString -> m Type'
getConstructorType' x l = do
  ~CodeCollection {..} <- asks codeCollection
  case M.lookup l _contracts of
    Nothing -> do
      --look through all the contracts get the _modifiers maps and check to see if l is a key in there

      let allModifierMap = M.unions $ map ((Con._modifiers) . snd) (M.toList _contracts)
      case M.lookup l allModifierMap of
        Nothing -> pure . bottom $ ("Unknown Contract or Modifier: " <> labelToText l) <$ x
        Just _ -> pure $ Top (S.singleton l) x
    Just c -> case _constructor c of
      Nothing -> pure $ Function (Unit x) (Static (SVMType.Contract l) x) x [] [] False
      Just Func {..} ->
        let ind = flip Static x . indexedTypeType . snd
            fArgs = toType' ind x _funcArgs
         in pure $ Function fArgs (Static (SVMType.Contract l) x) x [] [] False

getTypeErrors :: Type' -> [SourceAnnotation Text]
getTypeErrors (Bottom ts) = NE.toList ts
getTypeErrors _ = []

const' :: Type' -> Type' -> Type'
const' (Bottom es) (Bottom ess) = Bottom $ es <> ess
const' _           (Bottom ess) = Bottom ess
const' t           _            = t

detector :: CompilerDetector
detector = detector' (Rules False True False)

detector' :: Rules -> CompilerDetector
detector' test cc =
  let cc'@CodeCollection {..} = (\sa -> sa {_sourceAnnotationAnnotation = ""}) <$> cc
   in fromMaybe []
        . fmap (\(a :| as) -> getTypeErrors $ reduceType' emptyAnnotation (a : as))
        . NE.nonEmpty
        $ contractHelper test cc'
          <$> M.elems _contracts

contractHelper ::
  Rules ->
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  Type'
contractHelper test cc c =
  let constr = maybe M.empty (M.singleton "constructor") $ _constructor c
      funcsAndConstr = constr <> _functions c
      varTypes' = reduceType' (_contractContext c) $ varDeclHelper test cc c <$> M.elems (_storageDefs c)
      constTypes' = reduceType' (_contractContext c) $ constDeclHelper test cc c <$> M.elems (_constants c)
      constTypes'' = reduceType' (_contractContext c) $ constDeclHelper test cc c <$> M.elems (_flConstants cc)
      funcTypes' = reduceType' (_contractContext c) $ uncurry (functionHelper test cc c) <$> M.toList funcsAndConstr
      -- Inherited modifiers are typechecked once, in the contract that declares
      -- them, where any private state they touch is in scope. The merged copy a
      -- child carries would be checked against the child's storage, which has
      -- had the parent's private variables filtered out, and every such
      -- modifier came back as "Unknown variable".
      spanOf a = (_sourceAnnotationStart a, _sourceAnnotationEnd a)
      inheritedModifierSpans = S.fromList
        [ spanOf (_modifierContext m)
        | p <- fromMaybe [] (getParentsAnnotated cc c),
          m <- M.elems (_modifiers p)
        ]
      ownModifiers = filter ((`S.notMember` inheritedModifierSpans) . spanOf . _modifierContext) $ M.elems (_modifiers c)
      modifierTypes' = reduceType' (_contractContext c) $ modifierHelper test cc c <$> ownModifiers
  in reduceType' (_contractContext c) [varTypes', constTypes', funcTypes', constTypes'', modifierTypes']

varDeclHelper ::
  Rules ->
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  Annotated VariableDeclF ->
  Type'
varDeclHelper test cc c VariableDecl {..} =
  let ty = Static _varType _varContext
      mut = if _isImmutable
              then id
              else (\t -> case t of
                      Static{} -> Mutable t
                      _ -> t)
   in mut $ case _varInitialVal of
        Nothing -> ty
        Just e ->
          let r = R test cc c Nothing Nothing Nothing
           in runReader (evalStateT (ty ~> tcExpr e) ((Nothing, M.empty) :| [])) r

constDeclHelper ::
  Rules ->
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  Annotated ConstantDeclF ->
  Type'
constDeclHelper test cc c ConstantDecl {..} =
  let ty = Static _constType _constContext
      r = R test cc c Nothing Nothing Nothing
   in runReader (evalStateT (ty ~> tcExpr _constInitialVal) ((Nothing, M.empty) :| [])) r

checkOverrides ::
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  SolidString ->
  Annotated FuncF ->
  Type'
checkOverrides cc c funcName f =
  let ctx = f ^. funcContext
      mOs = f ^. funcOverrides
      tFuncName = labelToText funcName
      parentsWithSameFunc' =
        catMaybes $
          sequence . (_contractName &&& sequence . (id &&& (M.lookup funcName . _functions)))
            <$> fromMaybe [] (getParentsAnnotated cc c)
      grandparents = (\(_,(c',_)) -> maybe [] (map _contractName) $ getParentsAnnotated cc c') =<< parentsWithSameFunc'
      parentsWithSameFunc = filter ((`notElem` grandparents) . fst) parentsWithSameFunc'
   in case parentsWithSameFunc of
        [] -> case mOs of
          Nothing -> functionType ctx f
          Just _ -> bottom $ "Function " <> tFuncName <> " is declared override, but none of its parents have a function by the same name" <$ ctx
        ps@((n, (parent, p)) : _) -> case mOs of
          Nothing ->
            bottom $
              T.concat
                [ "Function ",
                  tFuncName,
                  " is not marked as override, but its parent(s) ",
                  T.intercalate ", " $ labelToText . fst <$> parentsWithSameFunc,
                  " have a function by the same name"
                ]
                <$ ctx
          Just [] -> case S.toList . S.fromList $ fst <$> ps of
            [_] -> if p ^. funcVirtual || parent ^. contractType == InterfaceType
                    then typecheckFuncs ctx f p
                    else bottom $
                      T.concat
                        [ "Function ",
                          tFuncName,
                          " is marked as override, but parent contract ",
                          labelToText n,
                          " does not mark the function as virtual"
                        ]
                        <$ ctx
            psNub ->
              bottom $
                T.concat
                  [ "Function ",
                    tFuncName,
                    " is marked as override, but does not specify which base contract to override. Options include ",
                    T.intercalate ", " $ labelToText <$> psNub
                  ]
                  <$ ctx
          Just os ->
            let parentMap = M.fromList parentsWithSameFunc
                parentFuncs = flip M.lookup parentMap <$> os
                invalidParentFuncs =
                  foldr
                    ( \a (ns, vs, es) -> case a of
                        (o, Nothing) -> (o : ns, vs, es)
                        (o, Just (_, f')) ->
                          if f' ^. funcVirtual
                            then case typecheckFuncs ctx f f' of
                              Bottom e -> (ns, vs, (o, e) : es)
                              _ -> (ns, vs, es)
                            else (ns, o : vs, es)
                    )
                    ([], [], [])
                    $ zip os parentFuncs
             in case invalidParentFuncs of
                  ([], [], []) -> functionType ctx f
                  (ns, vs, es) ->
                    let nMsg =
                          T.concat
                            [ "The following parent contracts don't have a function named ",
                              tFuncName,
                              ": ",
                              T.intercalate ", " $ labelToText <$> ns,
                              "\n"
                            ]
                        vMsg =
                          T.concat
                            [ "The following parent contracts don't have ",
                              tFuncName,
                              " marked as virtual: ",
                              T.intercalate ", " $ labelToText <$> vs,
                              "\n"
                            ]
                        eMsg =
                          T.concat
                            [ "The following parent contracts' signatures for ",
                              tFuncName,
                              " don't match the one found in ",
                              labelToText $ c ^. contractName,
                              ": ",
                              T.intercalate ", " $ (\(o, e) -> "In " <> labelToText o <> ":\n  " <> T.pack (concatMap (("\n  " ++) . show) e)) <$> es,
                              "\n"
                            ]
                     in bottom $
                          bool nMsg "" (null ns)
                            <> bool vMsg "" (null vs)
                            <> bool eMsg "" (null es)
                            <$ ctx

modifierHelper ::
  Rules ->
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  Annotated ModifierF ->
  Type'
modifierHelper test cc c m@SolidVM.Model.CodeCollection.Modifier {..} =
  let r =
        R test cc c Nothing Nothing $ Just m
      swap = uncurry $ flip (,)
      args =
        ( \(it, n) ->
            ( n,
              VarDefEntry (Just $ indexedTypeType it) Nothing n _modifierContext
            )
        )
          <$> (swap <$> _modifierArgs)
      contents' = case m ^. SolidVM.Model.CodeCollection.modifierContents of
                    Nothing       -> []
                    Just contents -> contents
    in runReader (statementsHelperM (M.fromList args) contents') r

functionHelper ::
  Rules ->
  Annotated CodeCollectionF ->
  Annotated ContractF ->
  SolidString ->
  Annotated FuncF ->
  Type'
functionHelper test cc c funcName f@Func {..} =
  let check = reduceType' _funcContext $ checkOverrides cc c funcName f :
        [ bottom $ "Unknown type: " <> name <$ (decl ^. funcContext)
        | decl <- f : _funcOverload, isNothing (decl ^. funcContents)
        , (_, it) <- (decl ^. funcArgs) ++ (decl ^. funcVals)
        , name <- unknownTypes (indexedTypeType it)
        ]
      unknownTypes (SVMType.Array t _) = unknownTypes t
      unknownTypes (SVMType.Mapping _ k v _ _) = unknownTypes k ++ unknownTypes v
      unknownTypes (SVMType.UnknownLabel name) = [name | not (inScope name)]
      unknownTypes _ = []
      declares owner n = M.member n (_structs owner) || M.member n (_enums owner) || M.member n (_userDefined owner)
      inScope name = case T.splitOn "." name of
        [n] -> declares c n || M.member n (_flStructs cc) || M.member n (_flEnums cc) || M.member n (_contracts cc)
        [owner, n] -> maybe False (\target -> declares target n) (M.lookup owner (_contracts cc))
        _ -> False
   in unlessBottom check $ \t' -> case f ^. funcContents of
        Nothing -> t'
        Just stmts ->
          if (funcName == "receive")
            then case (_funcArgs, _funcVals, _funcStateMutability, _funcVisibility) of
              ([], [], Just Payable, Just External) ->
                let r =
                      R test cc c (Just f) (Just funcName) Nothing
                    swap = uncurry $ flip (,)
                    args =
                      ( \(it, n) ->
                          ( n,
                            VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                          )
                      )
                        <$> (catMaybes $ sequence . swap <$> _funcArgs)
                    vals =
                      ( \(it, n) ->
                          ( n,
                            VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                          )
                      )
                        <$> (catMaybes $ sequence . swap <$> _funcVals)
                    argVals = M.fromList $ args ++ vals
                 in flip runReader r $ do
                      argTypes <- flip evalStateT ((Nothing, argVals) :| []) $
                        fmap catMaybes . for (M.elems argVals) $ \case
                          VarDefEntry mType _ _ x -> for mType $ \case
                            SVMType.UnknownLabel l -> withAnn ("Unknown type: " <> labelToText l) <$> getVarTypeByName' l x
                            t -> pure $ Static t x
                          _ -> pure Nothing
                      mods <- flip evalStateT ((Nothing, argVals) :| []) $
                        reduceType' _funcContext <$> traverse (uncurry checkModifier) _funcModifiers
                      ret <- statementsHelper argVals stmts
                      pure . reduceType' (f ^. funcContext) $ ret : mods : argTypes
              ([fArg], _, _, _) ->
                bottom $
                  ( T.concat
                      [ "Function `receive` must take no arguments, but has been given ",
                        T.pack $ show fArg
                      ]
                  )
                    <$ _funcContext
              (_, [fVal], _, _) ->
                bottom $
                  ( T.concat
                      [ "Function `receive` must have no return values, but has been given ",
                        T.pack $ show fVal
                      ]
                  )
                    <$ _funcContext
              _ -> bottom $ "Function `receive` must be External and Payable, but has not been declared so " <$ _funcContext
            else
              if (funcName == "fallback")
                then case (_funcVisibility) of
                  Just External ->
                    let r =
                          R test cc c (Just f) (Just funcName) Nothing
                        swap = uncurry $ flip (,)
                        args =
                          ( \(it, n) ->
                              ( n,
                                VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                              )
                          )
                            <$> (catMaybes $ sequence . swap <$> _funcArgs)
                        vals =
                          ( \(it, n) ->
                              ( n,
                                VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                              )
                          )
                            <$> (catMaybes $ sequence . swap <$> _funcVals)
                        argVals = M.fromList $ args ++ vals
                     in flip runReader r $ do
                          argTypes <- flip evalStateT ((Nothing, argVals) :| []) $
                            fmap catMaybes . for (M.elems argVals) $ \case
                              VarDefEntry mType _ _ x -> for mType $ \case
                                SVMType.UnknownLabel l -> withAnn ("Unknown type: " <> labelToText l) <$> getVarTypeByName' l x
                                t -> pure $ Static t x
                              _ -> pure Nothing
                          mods <- flip evalStateT ((Nothing, argVals) :| []) $
                            reduceType' _funcContext <$> traverse (uncurry checkModifier) _funcModifiers
                          ret <- statementsHelper argVals stmts
                          pure . reduceType' (f ^. funcContext) $ ret : mods : argTypes
                  _ -> bottom $ "Function `fallback` must be External, but has not been declared so " <$ _funcContext
            else
              let r =
                    R test cc c (Just f) (Just funcName) Nothing
                  swap = uncurry $ flip (,)
                  args =
                    ( \(it, n) ->
                        ( n,
                          VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                        )
                    )
                      <$> (catMaybes $ sequence . swap <$> _funcArgs)
                  vals =
                    ( \(it, n) ->
                        ( n,
                          VarDefEntry (Just $ indexedTypeType it) (indexedTypeLocation it) n _funcContext
                        )
                    )
                      <$> (catMaybes $ sequence . swap <$> _funcVals)
                  argVals = M.fromList $ args ++ vals
               in flip runReader r $ do
                    argTypes <- flip evalStateT ((Nothing, argVals) :| []) $
                      fmap catMaybes . for (M.elems argVals) $ \case
                        VarDefEntry mType _ _ x -> for mType $ \case
                          SVMType.UnknownLabel l -> withAnn ("Unknown type: " <> labelToText l) <$> getVarTypeByName' l x
                          t -> pure $ Static t x
                        _ -> pure Nothing
                    mods <- flip evalStateT ((Nothing, argVals) :| []) $
                      reduceType' _funcContext <$> traverse (uncurry checkModifier) _funcModifiers
                    ret <- statementsHelper argVals stmts
                    pure . reduceType' _funcContext $ ret : mods : argTypes
                  where checkModifier modName modArgs = do
                          e <- getModifierByNameRecursively funcName modName _funcContext
                          a <- productType' _funcContext <$> traverse tcExpr modArgs
                          apply e a Nothing

statementsHelperM ::
  (M.Map SolidString (Annotated VarDefEntryF)) ->
  [Annotated StatementF] ->
  Reader R Type'
statementsHelperM args ss = do
  fm <- asks modifier
  case fm of
    Nothing -> do
      x <- asks $ _contractContext . contract
      throw (ModifierError "you cannot return a value as part of a modifier" (show x))
    Just m -> do
      let x = _modifierContext m
      opts <- asks rules
      ~(ts', s) <- flip runStateT ((Nothing, args) :| []) $ traverse statementHelper ss
      let ret = case fst $ NE.head s of
            Nothing -> Unit x
            Just (Sum rs) ->
              runIdentity $
                foldr
                  ( \a mb ->
                      mb >>= \b -> case (a, b) of
                        (Bottom es, Bottom ess) -> pure $ Bottom (es <> ess)
                        (Bottom es, _) -> pure $ Bottom es
                        (_, Bottom ess) -> pure $ Bottom ess
                        _ -> do
                          t' <- typecheck' opts ignoreTops a b
                          case t' of
                            Bottom _ -> pure . bottom $ "not all paths return a value." <$ x
                            _ -> pure t'
                  )
                  (pure $ topType' x)
                  (NE.toList rs)
            Just r -> r
      pure $ reduceType' x $ ret : ts'

statementsHelper ::
  (M.Map SolidString (Annotated VarDefEntryF)) ->
  [Annotated StatementF] ->
  Reader R Type'
statementsHelper args ss = do
  mf <- asks function
  case mf of
    Nothing -> do
      x <- asks $ _contractContext . contract
      pure . bottom $ "Cannot use keyword 'return' outside of a function" <$ x
    Just f -> do
      let x = _funcContext f
      opts <- asks rules
      ~(ts', s) <- flip runStateT ((Nothing, args) :| []) $ traverse statementHelper ss
      let ret = case fst $ NE.head s of
            Nothing -> Unit x
            Just (Sum rs) ->
              runIdentity $
                foldr
                  ( \a mb ->
                      mb >>= \b -> case (a, b) of
                        (Bottom es, Bottom ess) -> pure $ Bottom (es <> ess)
                        (Bottom es, _) -> pure $ Bottom es
                        (_, Bottom ess) -> pure $ Bottom ess
                        _ -> do
                          t' <- typecheck' opts ignoreTops a b
                          case t' of
                            Bottom _ -> pure . bottom $ ("not all paths return a value: " <> T.pack (show rs)) <$ x
                            _ -> pure t'
                  )
                  (pure $ topType' x)
                  (NE.toList rs)
            Just r -> r
      pure $ reduceType' x $ ret : ts'

statementsHelper' :: SourceAnnotation Text -> [Annotated StatementF] -> SSS Type'
statementsHelper' x stmts = do
  modify $ NE.cons (Nothing, M.empty)
  anns <- reduceType' x <$> traverse statementHelper stmts
  modify $ \case
    _ :| [] -> error "statementsHelper': Stack underflow"
    (r, _) :| ((s, l) : rest) -> case (r, s) of
      (Nothing, Nothing) -> (Nothing, l) :| rest
      (Nothing, Just (Sum ss)) -> (Just (Sum (NE.cons (Unit x) ss)), l) :| rest
      (Just (Bottom es), Just (Bottom ess)) -> (Just (Bottom (es <> ess)), l) :| rest
      (Just (Bottom es), Nothing) -> (Just (Bottom es), l) :| rest
      (Nothing, Just (Bottom ess)) -> (Just (Bottom ess), l) :| rest
      (Just (Sum rs), Nothing) -> (Just (Sum rs), l) :| rest
      (Just rs, Nothing) -> (Just (Sum (rs :| [])), l) :| rest
      (Just (Sum rs), Just (Sum ss)) -> (Just (Sum (rs <> ss)), l) :| rest
      (Just rs, Just (Sum ss)) -> (Just (Sum (NE.cons rs ss)), l) :| rest
      (_, Just ss) -> (Just ss, l) :| rest
  pure anns

intArgs :: SourceAnnotation Text -> Type'
intArgs x =
  Sum $
    enumType' x
      :| [ intType' x,
           stringType' x,
           decimalType' x,
           bytesType' x,
           addressType' x,
           Product (stringType' x, intType' x, []) x
         ]

decimalArgs :: SourceAnnotation Text -> Type'
decimalArgs x =
  Sum $
    intType' x
      :| [ stringType' x,
           decimalType' x
         ]

stringArgs :: SourceAnnotation Text -> Type'
stringArgs x =
  Sum $
    stringType' x
      :| [ addressType' x,
           intType' x,
           boolType' x,
           bytesType' x,
           Product (bytesType' x, stringType' x, []) x,
           Product (intType' x, intType' x, []) x,
           Product (intType' x, intType' x, [intType' x]) x
         ]

addressArgs :: SourceAnnotation Text -> Type'
addressArgs x =
  Sum $
    stringType' x
      :| [ addressType' x,
           intType' x,
           bytesType' x,
           contractType' x
         ]

boolArgs :: SourceAnnotation Text -> Type'
boolArgs x =
  Sum $
    stringType' x
      :| [ boolType' x
         ]

byteArgs :: SourceAnnotation Text -> Type'
byteArgs x =
  Sum $
    stringType' x
      :| [ intType' x
         , addressType' x
         , Product (stringType' x, stringType' x, []) x
         , bytesType' x
         ]

endoF :: SourceAnnotation Text -> Type' -> Type'
endoF x t = Function t t x [] [] False

base64encodeType :: SourceAnnotation Text -> Type'
base64encodeType x = Sum $ endoF x (stringType' x) :| [endoF x $ bytesType' x]

base64urlencodeType :: SourceAnnotation Text -> Type' 
base64urlencodeType x = Sum $ endoF x (stringType' x) :| [endoF x $ bytesType' x]

keccak256Args :: SourceAnnotation Text -> Type'
keccak256Args x = topType' x

logArgs :: SourceAnnotation Text -> Type'
logArgs x = topType' x

sha256Args :: SourceAnnotation Text -> Type'
sha256Args x = topType' x

ripemd160Args :: SourceAnnotation Text -> Type'
ripemd160Args x = topType' x

modexpArgs :: SourceAnnotation Text -> Type'
modexpArgs x = Product (intType' x, intType' x, [intType' x]) x

ecAddArgs :: SourceAnnotation Text -> Type'
ecAddArgs x = Product (intType' x, intType' x, [intType' x, intType' x]) x

ecMulArgs :: SourceAnnotation Text -> Type'
ecMulArgs x = Product (intType' x, intType' x, [intType' x]) x

ecPairingArgs :: SourceAnnotation Text -> Type'
ecPairingArgs x = Sum
                $ (Static (SVMType.Array (SVMType.Int Nothing Nothing) Nothing) x)
               :| [ Static SVMType.Variadic x
                  , MultiVariate (intType' x) x
                  ]

poseidonArgs :: SourceAnnotation Text -> Type'
poseidonArgs x = Sum
               $ (Static (SVMType.Array (SVMType.Int Nothing Nothing) Nothing) x)
              :| [ Static SVMType.Variadic x
                 , MultiVariate (intType' x) x
                 ]

poseidon2CompressArgs :: SourceAnnotation Text -> Type'
poseidon2CompressArgs x = Product (intType' x, intType' x, []) x

-- | Parametrized Poseidon2 (params bytes select a registered instance).
intArrayType' :: SourceAnnotation Text -> Type'
intArrayType' = Static (SVMType.Array (SVMType.Int Nothing Nothing) Nothing)

poseidon2PermuteArgs :: SourceAnnotation Text -> Type'
poseidon2PermuteArgs x = Product (bytesType' x, intArrayType' x, []) x

poseidon2HashArgs :: SourceAnnotation Text -> Type'
poseidon2HashArgs x = Product (bytesType' x, intArrayType' x, [intType' x]) x

poseidon2HashBytesArgs :: SourceAnnotation Text -> Type'
poseidon2HashBytesArgs x = Product (bytesType' x, bytesType' x, [intType' x]) x

-- | Each BLS12-381 builtin has two shapes. The @bytes@ shape matches
--   EIP-2537's input layout exactly (one bytes argument, the precompile
--   contents). The integer-multivariate shape lets SolidVM contracts pass
--   coordinates directly without round-tripping through padded bytes.
--   Some builtins are fixed-arity in the int form (G1Add takes 4 ints,
--   G2Add takes 8); MSM and pairing are variadic so a single signature
--   covers any number of input terms.
--
-- | Sum signature: accept either the bytes form, OR a multivariate run of
--   integers (for the variadic-int form).
blsBytesOrIntList :: SourceAnnotation Text -> Type'
blsBytesOrIntList x =
  Sum
    $ bytesType' x
    :| [ Static SVMType.Variadic x,
         Static (SVMType.Array (SVMType.Int Nothing Nothing) Nothing) x,
         MultiVariate (intType' x) x
       ]

-- | Sum signature for the fixed-arity int forms (G1Add: 4 ints; G2Add:
--   8 ints). The Product covers the int-tuple shape exactly so off-arity
--   calls fail at typecheck rather than at runtime.
blsBytesOrIntTuple :: SourceAnnotation Text -> Type' -> Type'
blsBytesOrIntTuple x intProduct =
  Sum $ bytesType' x :| [intProduct]

bls12381G1AddArgs :: SourceAnnotation Text -> Type'
bls12381G1AddArgs x =
  blsBytesOrIntTuple x (Product (intType' x, intType' x, [intType' x, intType' x]) x)

bls12381G2AddArgs :: SourceAnnotation Text -> Type'
bls12381G2AddArgs x =
  blsBytesOrIntTuple
    x
    ( Product
        ( intType' x,
          intType' x,
          [intType' x, intType' x, intType' x, intType' x, intType' x, intType' x]
        )
        x
    )

-- | (msg, dst) -> hash_to_curve output. Both args are raw byte strings;
--   the message is whatever the application is hashing (signing root,
--   IBE identity, etc.) and the DST is the RFC 9380 §3.1 domain
--   separation tag.
bls12381HashToCurveArgs :: SourceAnnotation Text -> Type'
bls12381HashToCurveArgs x = Product (bytesType' x, bytesType' x, []) x

--This function should have multivariate type that represents any amount of string types
stringConcatArgs :: SourceAnnotation Text -> Type'
stringConcatArgs x = MultiVariate (stringType' x) x

requireArgs :: SourceAnnotation Text -> Type'
requireArgs x =
  Sum $
    boolType' x
      :| [ Product (boolType' x, topType' x, []) x
         ]

assertArgs :: SourceAnnotation Text -> Type'
assertArgs x = boolType' x

verifyCertArgs :: SourceAnnotation Text -> Type'
verifyCertArgs x = Product (stringType' x, stringType' x, []) x

verifyCertSignedByArgs :: SourceAnnotation Text -> Type'
verifyCertSignedByArgs x = Product (stringType' x, stringType' x, []) x

verifySignatureArgs :: SourceAnnotation Text -> Type'
verifySignatureArgs x = Product (stringType' x, stringType' x, [stringType' x]) x

selfdestructArgs :: SourceAnnotation Text -> Type'
selfdestructArgs x = addressType' x

getUserCertArgs :: SourceAnnotation Text -> Type'
getUserCertArgs x = addressType' x

mulmodArgs :: SourceAnnotation Text -> Type'
mulmodArgs x = Product (intType' x, intType' x, [intType' x]) x

blockhashArgs :: SourceAnnotation Text -> Type'
blockhashArgs x = intType' x

ecrecoverArgs :: SourceAnnotation Text -> Type'
ecrecoverArgs x = Product ( stringType' x
                          , intType' x
                          , [ Sum $ (stringType' x) :| [intType' x]
                          , Sum $ (stringType' x) :| [intType' x]
                          ]) x

verifyP256Args :: SourceAnnotation Text -> Type'
verifyP256Args x = Sum $
  Product ( bytesType' x
          , Sum $ (stringType' x) :| [intType' x]
          , [Sum $ (stringType' x) :| [intType' x]
          , Sum $ (stringType' x) :| [intType' x]
          , Sum $ (stringType' x) :| [intType' x]
          ]) x
  :| [ Product ( bytesType' x
               , Sum $ (stringType' x) :| [intType' x]
               , [Sum $ (stringType' x) :| [intType' x]
               , Sum $ (stringType' x) :| [bytesType' x]
               ]) x
     ]

addmodArgs :: SourceAnnotation Text -> Type'
addmodArgs x = Product (intType' x, intType' x, [intType' x]) x

payableArgs :: SourceAnnotation Text -> Type'
payableArgs x = addressType' x

parseCertArgs :: SourceAnnotation Text -> Type'
parseCertArgs x = stringType' x

createFuncArgs :: SourceAnnotation Text -> Type'
createFuncArgs x = Product (stringType' x, stringType' x, [Static SVMType.Variadic x]) x

saltCreateArgs :: SourceAnnotation Text -> Type'
saltCreateArgs x = Product (stringType' x, stringType' x, [stringType' x, Static SVMType.Variadic x]) x

fastForwardArgs :: SourceAnnotation Text -> Type'
fastForwardArgs x = Sum $ intType' x :| [Product (intType' x, intType' x, []) x]

-- setBlockContext(address proposer, address prevProposer, address prevIntendedProposer, uint prevRound)
setBlockContextArgs :: SourceAnnotation Text -> Type'
setBlockContextArgs x = Product (addressType' x, addressType' x, [addressType' x, intType' x]) x

getVarType' :: String -> SourceAnnotation Text -> SSS Type'
getVarType' "this" ctx = pure $ Static (SVMType.Address False) ctx
getVarType' s@('u' : 'i' : 'n' : 't' : n) ctx = case n of
  [] -> pure $ Function (intArgs ctx) (Static (SVMType.Int (Just False) Nothing) ctx) ctx [] [] False
  _ -> case readMaybe n of
    Just n' -> pure $ Function (intArgs ctx) (Static (SVMType.Int (Just False) (Just (n' `div` 8))) ctx) ctx [] [] False
    Nothing -> getVarTypeByName' (stringToLabel s) ctx
getVarType' s@('i' : 'n' : 't' : n) ctx = case n of
  [] -> pure $ Function (intArgs ctx) (Static (SVMType.Int (Just True) Nothing) ctx) ctx [] [] False
  _ -> case readMaybe n of
    Just n' -> pure $ Function (intArgs ctx) (Static (SVMType.Int (Just True) (Just (n' `div` 8))) ctx) ctx [] [] False
    Nothing -> getVarTypeByName' (stringToLabel s) ctx
getVarType' "address" ctx = pure $ Function (addressArgs ctx) (Static (SVMType.Address False) ctx) ctx [] [] False
--This is either the string() function or the string.member() function
getVarType' "string" ctx = pure $ Sum $ (Function (stringArgs ctx) (stringType' ctx) ctx [] [] False) :| [Static (SVMType.UnknownLabel "string") ctx]
getVarType' "decimal" ctx = pure $ Function (decimalArgs ctx) (Static (SVMType.Decimal) ctx) ctx [] [] False
getVarType' "bool" ctx = pure $ Function (boolArgs ctx) (boolType' ctx) ctx [] [] False
getVarType' s@('b' : 'y' : 't' : 'e' : 's' : n) ctx = case n of
  [] -> pure $ Function (byteArgs ctx) (Static (SVMType.Bytes Nothing Nothing) ctx) ctx [] [] False
  _ -> case readMaybe n of
    Just n' -> pure $ Function (byteArgs ctx) (Static (SVMType.Bytes Nothing (Just n')) ctx) ctx [] [] False
    Nothing -> getVarTypeByName' (stringToLabel s) ctx
getVarType' "byte" ctx = pure $ Function (byteArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "push" ctx = pure . Sum $ Function (topType' ctx) (Unit ctx) ctx [] [] False
                                   :| [Function (Unit ctx) (Unit ctx) ctx [] [] False]
getVarType' "identity" ctx = pure $ Function (topType' ctx) (topType' ctx) ctx [] [] False
getVarType' "base64encode" ctx = pure $ base64encodeType ctx
getVarType' "base64urlencode" ctx = pure $ base64urlencodeType ctx
getVarType' "variadic" ctx = pure $ Function (Static SVMType.Variadic ctx) (Static SVMType.Variadic ctx) ctx [] [] False
getVarType' "keccak256" ctx = pure $ Function (keccak256Args ctx) (Static (SVMType.Bytes Nothing (Just 32)) ctx) ctx [] [] False
getVarType' "log" ctx = pure $ Function (logArgs ctx) (Unit ctx) ctx [] [] False
getVarType' "sha256" ctx = pure $ Function (sha256Args ctx) (Static (SVMType.Bytes Nothing (Just 32)) ctx) ctx [] [] False
getVarType' "ripemd160" ctx = pure $ Function (ripemd160Args ctx) (Static (SVMType.Bytes Nothing (Just 20)) ctx) ctx [] [] False
getVarType' "modExp" ctx = pure $ Function (modexpArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "ecAdd" ctx = pure $ Function (ecAddArgs ctx) (Product (intType' ctx, intType' ctx, []) ctx) ctx [] [] False
getVarType' "ecMul" ctx = pure $ Function (ecMulArgs ctx) (Product (intType' ctx, intType' ctx, []) ctx) ctx [] [] False
getVarType' "ecPairing" ctx = pure $ Function (ecPairingArgs ctx) (boolType' ctx) ctx [] [] False
-- The return type for *Add and *Msm is intentionally permissive (bytes)
-- so callers can use it in either form; the actual runtime return is
-- 'bytes' when called with bytes input and a tuple/STuple when called
-- with int args. The typechecker can't distinguish those statically
-- without a more elaborate dispatch, so we keep it as bytes here and
-- rely on callers to use the form whose return shape matches their
-- destination variable.
getVarType' "bls12381G1Add" ctx = pure $ Function (bls12381G1AddArgs ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381G1Msm" ctx = pure $ Function (blsBytesOrIntList ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381G2Add" ctx = pure $ Function (bls12381G2AddArgs ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381G2Msm" ctx = pure $ Function (blsBytesOrIntList ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381Pairing" ctx = pure $ Function (blsBytesOrIntList ctx) (boolType' ctx) ctx [] [] False
getVarType' "bls12381MapFpToG1" ctx = pure $ Function (bytesType' ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381MapFp2ToG2" ctx = pure $ Function (bytesType' ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381HashToCurveG1" ctx = pure $ Function (bls12381HashToCurveArgs ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381HashToCurveG2" ctx = pure $ Function (bls12381HashToCurveArgs ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381DecompressG1" ctx = pure $ Function (bytesType' ctx) (bytesType' ctx) ctx [] [] False
getVarType' "bls12381DecompressG2" ctx = pure $ Function (bytesType' ctx) (bytesType' ctx) ctx [] [] False
getVarType' "poseidon" ctx = pure $ Function (poseidonArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "poseidon2" ctx = pure $ Function (poseidonArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "poseidon2Compress" ctx = pure $ Function (poseidon2CompressArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "poseidon2Permute" ctx = pure $ Function (poseidon2PermuteArgs ctx) (intArrayType' ctx) ctx [] [] False
getVarType' "poseidon2Hash" ctx = pure $ Function (poseidon2HashArgs ctx) (intArrayType' ctx) ctx [] [] False
getVarType' "poseidon2HashBytes" ctx = pure $ Function (poseidon2HashBytesArgs ctx) (intArrayType' ctx) ctx [] [] False
getVarType' "poseidon2gl" ctx = pure $ Function (poseidonArgs ctx) (intArrayType' ctx) ctx [] [] False
getVarType' "poseidon2glBytes" ctx = pure $ Function (bytesType' ctx) (intArrayType' ctx) ctx [] [] False
getVarType' "selfdestruct" ctx = pure $ Function (selfdestructArgs ctx) (boolType' ctx) ctx [] [] False
getVarType' "require" ctx = pure $ Function (requireArgs ctx) (Unit ctx) ctx [] [] False
getVarType' "assert" ctx = pure $ Function (assertArgs ctx) (Unit ctx) ctx [] [] False
getVarType' "verifyCert" ctx = pure $ Function (verifyCertArgs ctx) (boolType' ctx) ctx [] [] False
getVarType' "verifyCertSignedBy" ctx = pure $ Function (verifyCertSignedByArgs ctx) (boolType' ctx) ctx [] [] False
getVarType' "verifySignature" ctx = pure $ Function (verifySignatureArgs ctx) (boolType' ctx) ctx [] [] False
getVarType' "getUserCert" ctx = pure $ Function (getUserCertArgs ctx) (certType' ctx) ctx [] [] False
getVarType' "addmod" ctx = pure $ Function (addmodArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "mulmod" ctx = pure $ Function (mulmodArgs ctx) (intType' ctx) ctx [] [] False
getVarType' "payable" ctx = pure $ Function (payableArgs ctx) (Static (SVMType.Address True) ctx) ctx [] [] False
getVarType' "blockhash" ctx = pure $ Function (blockhashArgs ctx) (Static (SVMType.Bytes Nothing (Just 32)) ctx) ctx [] [] False
getVarType' "ecrecover" ctx = pure $ Function (ecrecoverArgs ctx) (addressType' ctx) ctx [] [] False
getVarType' "verifyP256" ctx = pure $ Function (verifyP256Args ctx) (boolType' ctx) ctx [] [] False
getVarType' "parseCert" ctx = pure $ Function (parseCertArgs ctx) (certType' ctx) ctx [] [] False
getVarType' "create" ctx = pure $ Function (createFuncArgs ctx) (addressType' ctx) ctx [] [] False
getVarType' "create2" ctx = pure $ Function (saltCreateArgs ctx) (addressType' ctx) ctx [] [] False
getVarType' "fastForward" ctx = do
  test <- asks $ isRunningTests . rules
  if test
    then pure $ Function (fastForwardArgs ctx) (Unit ctx) ctx [] [] False
    else pure . bottom $ "fastForward can only be called while running tests" <$ ctx
getVarType' "setBlockContext" ctx = do
  test <- asks $ isRunningTests . rules
  if test
    then pure $ Function (setBlockContextArgs ctx) (Unit ctx) ctx [] [] False
    else pure . bottom $ "setBlockContext can only be called while running tests" <$ ctx
getVarType' "Util" ctx = pure $ Static (SVMType.UnknownLabel "Util") ctx
getVarType' "msg" ctx = pure $ Static (SVMType.UnknownLabel "msg") ctx
getVarType' "tx" ctx = pure $ Static (SVMType.UnknownLabel "tx") ctx
getVarType' "block" ctx = pure $ Static (SVMType.UnknownLabel "block") ctx
getVarType' "abi" ctx = pure $ Static (SVMType.UnknownLabel "abi") ctx
getVarType' "super" ctx = pure $ Static (SVMType.UnknownLabel "super") ctx
getVarType' name ctx = do
  c <- asks contract
  let varDefy = M.lookup (stringToLabel name) (_storageDefs c)
  case varDefy of
    Just _ -> do
      case _varType <$> varDefy of
        Just (SVMType.UserDefined ggg b) -> return (Mutable $ Static (SVMType.UserDefined ggg b) ctx)
        _ -> getVarTypeByName' (stringToLabel name) ctx
    Nothing -> do
      case filter (userDefinedHelper (stringToLabel name) . _varType) [x | x <- (M.elems (_storageDefs c))] of
        (l:_) ->
          let vt = _varType l
           in pure . Mutable $ case _varInitialVal l of
                Just _ -> Static vt ctx
                _ -> Static (SVMType.actual vt) ctx
        [] -> getVarTypeByName' (stringToLabel name) ctx

userDefinedHelper :: SolidString -> Type -> Bool
userDefinedHelper nam (SVMType.UserDefined a _) = if a == nam then True else False
userDefinedHelper _ _ = False

userTypeHelper' :: Maybe SolidString -> SVMType.Type
userTypeHelper' (Just "bool") = SVMType.Bool
userTypeHelper' (Just "string") = SVMType.String $ Just True
userTypeHelper' (Just "int") = (SVMType.Int (Just True) Nothing)
userTypeHelper' (Just "uint") = (SVMType.Int (Just False) Nothing)
userTypeHelper' (Just "bytes") = (SVMType.Bytes (Just True) Nothing)
userTypeHelper' (Just "byte") = (SVMType.Bytes Nothing $ Just 1)
userTypeHelper' _ = SVMType.Bool --TODO fix this

getFunctionByNameRecursively :: SolidString -> SourceAnnotation Text -> SSS Type'
getFunctionByNameRecursively name ctx = do
  cName <- asks $ _contractName . contract
  recursively ctx $ do
    c <- asks contract
    let isParent = cName /= c ^. contractName
    case M.lookup name $ c ^. functions of
      Just theFunc -> pure $ filterFuncs ctx name theFunc $ External : bool [] [Private] isParent
      Nothing -> case M.lookup name $ c ^. events of
        Just theEvent -> pure $ eventType ctx theEvent
        Nothing -> pure . bottom $ "Unknown variable " <> labelToText name <$ ctx

getModifierByNameRecursively :: SolidString -> SolidString -> SourceAnnotation Text -> SSS Type'
getModifierByNameRecursively funcName name ctx = recursively ctx $ do
  c <- asks contract
  case M.lookup name $ c ^. modifiers of
    Just theMod -> pure $ modifierType ctx theMod
    Nothing -> do
      cc <- asks codeCollection
      case M.lookup name $ cc ^. contracts of
        Just c' -> if funcName /= "constructor"
          then pure . bottom $ "Parent constructors can only be invoked from the contract's constructor" <$ ctx
          else case c' ^. constructor of
            Just f -> pure $ functionType ctx f
            Nothing -> pure $ Function (Unit ctx) (Unit ctx) ctx [] [] False
        Nothing -> pure . bottom $ "Could not find contract modifier " <> labelToText name <$ ctx

getVarTypeByName' :: SolidString -> SourceAnnotation Text -> SSS Type'
getVarTypeByName' name ctx = do
  mVar <- foldr (lookupVar . snd) Nothing <$> get
  case mVar of
    Just BlankEntry -> error "getVarTypeByName' BlankEntry: I don't think this can happen"
    Just VarDefEntry {..} -> pure . Mutable $ case vardefType of
      Just t -> Static t ctx
      Nothing -> Top (S.singleton name) ctx
    Nothing -> do
      c <- asks contract
      cc <- asks codeCollection
      let mVarDecl = ((\v -> (Mutable, _varType v, ctx)) <$> M.lookup name (_storageDefs c))
              <|> ((\v -> (id, _constType v, ctx)) <$> M.lookup name (_constants c))
              <|> ((\v -> (id, _constType v, ctx)) <$> M.lookup name (_flConstants cc))
              <|> (const (id, SVMType.Enum Nothing name Nothing, ctx) <$> M.lookup name (_enums c))
              <|> (const (id, SVMType.Enum Nothing name Nothing, ctx) <$> M.lookup name (_flEnums cc))
              <|> (const (id, SVMType.Struct Nothing name, ctx) <$> M.lookup name (_flStructs cc))
              <|> (const (id, SVMType.Struct Nothing name, ctx) <$> M.lookup name (_structs c))
              <|> (const (id, SVMType.Error Nothing name, ctx) <$> M.lookup name (_errors c))
              <|> (const (id, SVMType.Error Nothing name, ctx) <$> M.lookup name (_flErrors cc))
      case mVarDecl of
        Just (mut, e@(SVMType.Enum {}), ctx') ->
          pure . Sum $
            (mut $ Static e ctx')
              :| [ Function (Static e ctx') (Static e ctx') ctx' [] [] False,
                   Function (intType' ctx') (Static e ctx') ctx' [] [] False
                 ]
        Just (mut, s@(SVMType.Struct _ struct), ctx') -> do
          fields <- fmap snd <$> lookupStruct struct
          let fArgs = toType' (flip Static ctx) ctx fields
          pure . Sum $
            (mut $ Static s ctx')
              :| [ Function fArgs (Static s ctx') ctx' [] [] False
                 ]
        Just (_, e@(SVMType.Error _ err), ctx') -> do
          args <- lookupError err
          let eArgs = toType' (flip Static ctx . snd) ctx args
          pure . Sum $
            (Static e ctx')
              :| [ Function eArgs (Static e ctx') ctx' [] (Just . fst <$> args) False
                 ]
        Just (mut, t, ctx') -> pure . mut $ Static t ctx'
        Nothing ->
          getFunctionByNameRecursively name ctx >>= \case
            b@Bottom {} -> do
              case M.lookup name $ _contracts cc of
                Just Contract{_parents=ps} -> do
                  let ctrct = Static (SVMType.Contract name) ctx
                      lbl = Static (SVMType.UnknownLabel name) ctx
                      pContracts = (\p -> Static (SVMType.Contract p) ctx) <$> ps
                      pLabels = (\p -> Static (SVMType.UnknownLabel p) ctx) <$> ps
                      cs = M.keys . M.filter (elem name . _parents) $ _contracts cc
                      cContracts = (\p -> Static (SVMType.Contract p) ctx) <$> cs
                      cLabels = (\p -> Static (SVMType.UnknownLabel p) ctx) <$> cs
                  pure . Sum $
                        ctrct
                          :| [ Function
                                 (Sum (Static (SVMType.Address False) ctx :| [ctrct, lbl] ++ pContracts ++ pLabels ++ cContracts ++ cLabels))
                                 ctrct
                                 ctx
                                 []
                                 []
                                 False
                             ]
                Nothing -> pure $ do
                  case M.lookup name $ _flFuncs cc of
                    Just f -> functionType ctx f
                    Nothing -> b
            t -> pure t
  where
    lookupVar m Nothing = M.lookup name m
    lookupVar _ t = t

ignoreTops :: Monad m => SourceAnnotation Text -> SolidString -> Type -> m Type'
ignoreTops ann _ _ = pure $ topType' ann

setVarType' :: SourceAnnotation Text -> SolidString -> Type -> SSS Type'
setVarType' ctx name ty = state setType'
  where
    setType' (m :| ms) = case M.lookup name $ snd m of
      Nothing -> case ms of
        [] -> (bottom $ ("Unknown variable: " <> labelToText name) <$ ctx, m :| [])
        (r : est) -> NE.cons m <$> setType' (r :| est)
      Just BlankEntry -> (bottom $ ("Variable listed as BlankEntry: " <> labelToText name) <$ ctx, m :| ms)
      Just t@VarDefEntry {..} -> case vardefType of
        Nothing ->
          let t' = t {vardefType = Just ty}
           in (Static ty ctx, (M.insert name t' <$> m) :| ms)
        Just ty' -> case typecheckStatic ty ty' of
          Right ty'' -> (Static ty'' ctx, m :| ms)
          Left e -> (bottom $ ("Variable " <> labelToText name <> " being updated with wrong type: " <> e) <$ ctx, m :| ms)

pushLocalVariable :: Annotated VarDefEntryF -> SSS ()
pushLocalVariable BlankEntry = pure ()
pushLocalVariable v@VarDefEntry {..} = modify $ \case
  (r, x) :| xs -> (r, M.insert vardefName v x) :| xs

pushLocalVariables :: [Annotated VarDefEntryF] -> SSS ()
pushLocalVariables = traverse_ pushLocalVariable

statementHelper :: Annotated StatementF -> SSS Type'
statementHelper (IfStatement cond thens mElse x) = do
  cs <- tcExpr cond
  ts <- statementsHelper' x thens
  es <- statementsHelper' x $ fromMaybe [] mElse
  pure $ reduceType' x [cs, ts, es]
statementHelper (TryCatchStatement tryStatmenets catchMap x) = do
  cc <- asks codeCollection
  cntrct <- asks contract
  let errorParams =
        concatMap
          ( \y -> case M.lookup y $ _errors cntrct of
              Just z -> pure z
              Nothing -> maybe [] pure (M.lookup y $ _flErrors cc)
          )
          $ M.keys catchMap
      zipped =
        zipWith
          (curry (\case (y, Just z) -> zip y z; _ -> error "errorParams and catchMap don't match"))
          errorParams
          (map (fst . snd) (M.toList catchMap))

      paramsToDefs :: [((SolidString, IndexedType, a), SolidString)] -> [Annotated VarDefEntryF]
      paramsToDefs [] = []
      paramsToDefs (((_, a, _), b) : xs) = (VarDefEntry (Just $ indexedTypeType a) Nothing b x) : (paramsToDefs xs)
      localVarDefs = concatMap paramsToDefs zipped

  pushLocalVariables localVarDefs
  ts <- statementsHelper' x tryStatmenets
  es <- statementsHelper' x (concatMap (snd . snd) (M.toList catchMap))
  pure $ reduceType' x [ts, es]
statementHelper (SolidityTryCatchStatement expr mtpl successStatements catchMap x) = do
  cs <- tcExpr expr

  let errValsToVarDefs :: [Maybe (SolidString, SVMType.Type)] -> [Annotated VarDefEntryF]
      errValsToVarDefs [] = []
      errValsToVarDefs (Nothing : xs) = errValsToVarDefs xs
      errValsToVarDefs ((Just (name, ty)) : xs) = (VarDefEntry (Just ty) Nothing name x) : (errValsToVarDefs xs)
      successValsToVarDefs :: Maybe [(SolidString, SVMType.Type)] -> [Annotated VarDefEntryF]
      successValsToVarDefs Nothing = []
      successValsToVarDefs (Just xs) = errValsToVarDefs $ map Just xs
  let localVarDefs = (errValsToVarDefs $ (map (fst . snd) (M.toList catchMap))) ++ successValsToVarDefs mtpl
  pushLocalVariables localVarDefs

  ts <- statementsHelper' x successStatements
  es <- statementsHelper' x (concatMap (snd . snd) (M.toList catchMap))
  pure $ reduceType' x [cs, ts, es]
statementHelper (WhileStatement cond body x) = do
  cs <- tcExpr cond
  bs <- statementsHelper' x body
  pure $ reduceType' x [cs, bs]
statementHelper (ForStatement mInit mCond mPost body x) = do
  -- Push a new scope for the entire for loop (so loop variable is scoped to the loop)
  modify $ NE.cons (Nothing, M.empty)
  is <- maybe (pure $ topType' x) (simpleStatementHelper x) mInit
  cs <- maybe (pure $ topType' x) tcExpr mCond
  ps <- maybe (pure $ topType' x) tcExpr mPost
  bs <- statementsHelper' x body
  -- Pop the for loop scope
  modify $ \case
    _ :| [] -> error "ForStatement: Stack underflow"
    _ :| (s : rest) -> s :| rest
  pure $ reduceType' x [is, cs, ps, bs]
statementHelper (Block x) = pure $ topType' x
statementHelper (DoWhileStatement body cond x) = do
  cs <- tcExpr cond
  bs <- statementsHelper' x body
  pure $ reduceType' x [bs, cs]
statementHelper (Continue x) = pure $ topType' x
statementHelper (Break x) = pure $ topType' x
statementHelper (Return mExpr x) = do
  mf <- asks function
  fm <- asks modifier
  case (fm,mf) of
    (Nothing,Nothing) -> pure . bottom $ "Cannot use keyword 'return' outside of a function" <$ x
    (Nothing,Just f) -> do
      let fRets = toType' (flip Static x . indexedTypeType . snd) x $ _funcVals f
      t' <- fRets ~> maybe (pure $ Unit x) tcExpr mExpr
      modify $ \((ret, locals) :| rest) -> case ret of
        Nothing -> (Just t', locals) :| rest
        Just (Sum _) -> (Just t', locals) :| rest
        _ -> (ret, locals) :| rest
      pure t'
    (Just _, _) -> maybe (pure $ Unit x) tcExpr mExpr

statementHelper (Throw e x) = do
  et <- tcExpr e
  pure $ reduceType' x [et]
statementHelper (ModifierExecutor x) = pure $ topType' x
statementHelper (EmitStatement eventName vals x) = do
  e <- tcExpr $ Variable x eventName
  a <- productType' x <$> traverse (tcExpr . snd) vals
  apply e a $ traverse fst vals
statementHelper (RevertStatement mErrorName args x) = do
  e <- case mErrorName of
         Nothing -> pure $ sumType' (Function (Unit x) (Unit x) x [] [Nothing] False) (Function (stringType' x) (Unit x) x [] [Nothing] False)
         Just errorName -> tcExpr $ Variable x errorName
  a <- productType' x <$> traverse tcExpr args
  apply e a Nothing
statementHelper (UncheckedStatement body x) =
  statementsHelper' x body
statementHelper (AssemblyStatement _ x) = pure $ topType' x
statementHelper (SimpleStatement stmt x) = simpleStatementHelper x stmt

simpleStatementHelper :: SourceAnnotation Text -> Annotated SimpleStatementF -> SSS Type'
simpleStatementHelper x (VariableDefinition vdefs Nothing)
  | any (isNothing . getVarDefType) vdefs =
      pure . bottom $ "inferred variable declaration requires an initializer" <$ x
  | length vdefs /= 1 =
      pure . bottom $ "tuple declaration requires an initializer" <$ x
simpleStatementHelper x (VariableDefinition vdefs mExpr) = do
  vdefs' <- traverse (varDefsToType' x) vdefs
  pushLocalVariables $ (\(vdef, t') -> case t' of
      Static t _ -> case vdef of
        BlankEntry -> BlankEntry
        _ -> vdef{vardefType = Just t}
      _ -> vdef
    ) <$> zip vdefs vdefs'
  case reduceType' x vdefs' of
    b@Bottom{} -> pure b
    _ -> do
      let ts' = toType x vdefs'
      ts' ~> maybe (pure $ topType' x) tcExpr mExpr
simpleStatementHelper _ (ExpressionStatement expr) =
  tcExpr expr

tcExpr :: Annotated ExpressionF -> SSS Type'
tcExpr (Binary x "+" a b) =
  sumType [intType' x, stringType' x, decimalType' x, bytesType' x] ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "-" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "*" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "/" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "%" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "|" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "&" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "^" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "**" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "<<" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x ">>" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x ">>>" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x ">>>=" a b) =
  intType' x ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x ">>=" a b) =
  intType' x ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "<<=" a b) =
  intType' x ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "+=" a b) =
  sumType [intType' x, stringType' x, decimalType' x] ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "-=" a b) =
  sumType' (intType' x) (decimalType' x) ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "*=" a b) =
  sumType' (intType' x) (decimalType' x) ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "/=" a b) =
  sumType' (intType' x) (decimalType' x) ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "%=" a b) =
  sumType' (intType' x) (decimalType' x) ~> (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary x "|=" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "&=" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "^=" a b) =
  intType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "||" a b) =
  boolType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "&&" a b) =
  boolType' x ~> tcExpr a <~> tcExpr b
tcExpr (Binary x "!=" a b) =
  tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary x "==" a b) =
  tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary x "<" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary x ">" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary x ">=" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary x "<=" a b) =
  sumType' (intType' x) (decimalType' x) ~> tcExpr a <~> tcExpr b !> pure (boolType' x)
tcExpr (Binary _ "=" a b) = (mutable <$> tcExpr a) <~> tcExpr b
tcExpr (Binary _ _ a b) =
  (tcExpr a <~> tcExpr b)
tcExpr (PlusPlus x a) =
  intType' x ~> (mutable <$> tcExpr a)
tcExpr (MinusMinus x a) = do
  intType' x ~> (mutable <$> tcExpr a)
tcExpr (NewExpression x b@SVMType.Bytes {} mSalt) = do
  let saltType = pure $ maybe (topType' x) (const . bottom $ "Cannot use a salt when creating a new byte array" <$ x) mSalt
      fArgs = Static (SVMType.Int Nothing Nothing) x
      fRets = Static b x
  saltType !> (pure . Sum $ fRets :| [Function fArgs fRets x [] [] False])
tcExpr (NewExpression x a@SVMType.Array {} mSalt) = do
  let saltType = pure $ maybe (topType' x) (const . bottom $ "Cannot use a salt when creating a new array" <$ x) mSalt
      fArgs = Static (SVMType.Int Nothing Nothing) x
      fRets = Static a x
  saltType !> (pure . Sum $ fRets :| [Function fArgs fRets x [] [] False])
tcExpr (NewExpression x (SVMType.UnknownLabel l) mSalt) = do
  let saltType = maybe (pure $ topType' x) tcExpr mSalt
  saltType !> getConstructorType' x l
tcExpr (NewExpression x (SVMType.Contract l) mSalt) = do
  let saltType = maybe (pure $ topType' x) tcExpr mSalt
  saltType !> getConstructorType' x l
tcExpr (NewExpression x t mSalt) = do
  let saltType = pure $ maybe (topType' x) (const . bottom $ ("Cannot use a salt when creating a new " <> showType t) <$ x) mSalt
  saltType !> (pure . bottom $ ("Cannot use keyword 'new' in conjuction with type " <> showType t) <$ x)
tcExpr (IndexAccess _ a (Just b)) = do
  a' <- tcExpr a
  b' <- tcExpr b
  typecheckIndex a' b'
tcExpr (IndexAccess _ a Nothing) = tcExpr a
tcExpr (MemberAccess x var name) | name `elem` ["call", "delegatecall", "staticcall"] =
  sumType' (addressType' x) (addressType' x) ~> tcExpr var !> (pure $
      Function (Product (stringType' x, Static SVMType.Variadic x, []) x)
               (Static SVMType.Variadic x)
               x [] [] False
    )
tcExpr (MemberAccess x var "derive") =
  sumType' (addressType' x) (addressType' x) ~> tcExpr var !> (pure $
      Function (Product (stringType' x, stringType' x, [Static SVMType.Variadic x]) x)
               (Static SVMType.Variadic x)
               x [] [] False
    )
tcExpr (MemberAccess x var "truncate") = do
  decimalType' x ~> tcExpr var !> (pure $
      Function (intType' x)
               (decimalType' x)
               x [] [] False
    )
tcExpr (MemberAccess _ a fieldName) = do
  t <- tcExpr a
  typecheckMember t fieldName
tcExpr (FunctionCall x (MemberAccess g (Variable wow nam) "wrap") args) = do
  -- This is a special check for user defined types
  c <- asks contract
  if M.member nam (_userDefined c) -- If this var is a userDefined and only has one arguemnet, otherwise do usualy fuction handleing with MemeberAccess
    then do
      case args of
        [e] -> do
          let check = case M.lookup nam (_userDefined c) of
                Just "uint" -> intType' x ~> tcExpr e
                Just "int" -> intType' x ~> tcExpr e
                Just "string" -> stringType' x ~> tcExpr e
                Just "bool" -> boolType' x ~> tcExpr e
                Just "bytes" -> bytesType' x ~> tcExpr e
                _ -> pure . bottom $ "type not supported for user defined types" <$ x
          let actualTypeOfUserDefinedVar = userTypeHelper' $ M.lookup nam (_userDefined c)
          check !> (pure $ (Static (SVMType.UserDefined nam actualTypeOfUserDefinedVar) x))
        _ -> pure . bottom $ "'wrap' must take one argument" <$ x
    else do
      e <- tcExpr (MemberAccess g (Variable wow nam) "wrap")
      a <- productType' x <$> traverse tcExpr args
      apply e a Nothing
tcExpr (FunctionCall x (MemberAccess g (Variable wow nam) "unwrap") args) = do
  -- Special function to catch user defined types using unwrap
  c <- asks contract
  if M.member nam $ _userDefined c
    then do
      case args of
        [e] -> do
          expressionResult <- tcExpr e
          let actualTypeOfUserDefinedVar = userTypeHelper' $ M.lookup nam (_userDefined c)
          let check =
                ( case fromMutable expressionResult of
                    Static (SVMType.UserDefined name actual) _ -> pure $ checkerUserDefinedGetType (SVMType.UserDefined name actual) nam x
                    _ -> pure . bottom $ ("Passing a non user defined type inside unwrap function of user defined type: " <> T.pack (show expressionResult)) <$ x
                )
          check !> (pure $ (Static (actualTypeOfUserDefinedVar) x))
        _ -> pure . bottom $ "'unwrap' must take one argument" <$ x
    else do
      --Case of not user defines, for other functions that define a wrap and unwrap
      e <- tcExpr (MemberAccess g (Variable wow nam) "unwrap")
      a <- productType' x <$> traverse tcExpr args
      apply e a Nothing
  where
    checkerUserDefinedGetType :: Type -> SolidString -> SourceAnnotation Text -> Type'
    checkerUserDefinedGetType (SVMType.UserDefined nameOfVar actuall) namm spot =
      if namm == nameOfVar
        then case actuall of
          (SVMType.Int _ _) -> (intType' spot)
          (SVMType.String _) -> (stringType' spot)
          SVMType.Bool -> (boolType' spot)
          (SVMType.Bytes _ _) -> (bytesType' spot)
          _ -> bottom $ "Not supported for casting such type to user defined type" <$ spot
        else bottom $ "Wrong User defined type" <$ spot
    checkerUserDefinedGetType _ _ spot = bottom $ "Wrong User defined type" <$ spot
tcExpr (Variable x "type") =
  pure $ Function (Static SVMType.Variadic x)
                  (Static (SVMType.UnknownLabel "type") x)
                  x [] [] False
tcExpr (FunctionCall x expr args) = do
  typed <- asks $ typedHashes . rules
  case (typed, expr, args) of
    (True, Variable _ "keccak256", [StringLiteral{}]) -> pure digest
    (True, Variable _ "keccak256", [arg]) -> bytesType' x ~> tcExpr arg !> pure digest
    (True, Variable _ "keccak256", _) -> pure $ bottom $ "keccak256 expects one bytes argument" <$ x
    (True, Variable _ "keccak256RLP", _) -> (productType' x <$> traverse tcExpr args) !> pure digest
    _ -> do
      e <- tcExpr expr
      a <- productType' x <$> traverse tcExpr args
      apply e a Nothing
  where
    digest = Static (SVMType.Bytes Nothing (Just 32)) x
tcExpr (Unitary x "-" a) = sumType' (Static (SVMType.Int (Just True) Nothing) x) (decimalType' x) ~> tcExpr a
tcExpr (Unitary x "++" a) = intType' x ~> (mutable <$> tcExpr a)
tcExpr (Unitary x "--" a) = intType' x ~> (mutable <$> tcExpr a)
tcExpr (Unitary x "!" a) = boolType' x ~> tcExpr a
tcExpr (Unitary x "delete" a) = do
  t <- mutable <$> tcExpr a
  declared <- case a of
    Variable _ name -> gets $ listToMaybe . mapMaybe (M.lookup name . snd) . NE.toList
    _ -> pure Nothing
  declaredType <- traverse (varDefsToType' x) declared
  let arrayOrStruct = \case
        Static SVMType.Array{} _ -> True
        Static SVMType.Struct{} _ -> True
        Sum ts -> any arrayOrStruct ts
        _ -> False
  pure $ case (t, fromMutable t, declared) of
    (Bottom{}, _, _) -> t
    -- A mapping keeps no list of its keys, so there is nothing to clear.
    (_, Static SVMType.Mapping{} _, _) -> bottom $ "Cannot delete a mapping" <$ x
    -- A storage reference names a place; it has no empty value of its own.
    -- An array or struct variable not declared memory may be one.
    (_, _, Just VarDefEntry {_vardefLocation = location})
      | location == Just Storage || (isNothing location && any (arrayOrStruct . fromMutable) declaredType) -> bottom $ "Cannot delete a storage reference" <$ x
    _ -> Unit x
tcExpr (Unitary _ _ a) = tcExpr a
tcExpr (Ternary x a b c) =
  boolType' x ~> tcExpr a !> tcExpr b <~> tcExpr c
tcExpr (BoolLiteral x _) = pure $ boolType' x
tcExpr (NumberLiteral x n _) = if n < 0
                                  then pure $ Static (SVMType.Int (Just True) Nothing) x
                                  else pure $ intType' x
tcExpr (DecimalLiteral x _) = pure $ decimalType' x
tcExpr (StringLiteral x _) = pure $ stringType' x
tcExpr (AddressLiteral x _) = pure $ addressType' x
-- | Hex string literals (@hex"..."@) are evaluated to 'SBytes' at
--   runtime (see 'expToVar'' in @Blockchain.SolidVM@). Reporting them
--   as 'string' here causes a type mismatch any time a contract
--   assigns one to a 'bytes' variable, even though the value really is
--   bytes. Align the static type with the runtime so the two agree.
tcExpr (HexaLiteral x _) = pure . Sum $ (bytesType' x) :| [stringType' x]
tcExpr (InlineBoundsCheck x _ _ a) = intType' x ~> tcExpr a
tcExpr (TupleExpression x es) =
  productType' x <$> traverse (maybe (pure $ topType' x) tcExpr) es
tcExpr (ArrayExpression x es) = do
  t' <- foldr (<~>) (pure $ topType' x) $ tcExpr <$> es
  pure $ case t' of
    (Static t _) -> Static (SVMType.Array t Nothing) x
    Mutable (Static t _) -> Mutable $ Static (SVMType.Array t Nothing) x
    _ -> t'
tcExpr (Variable x name) = getVarType' (labelToString name) x
tcExpr (ObjectLiteral x _) = pure . bottom $ "Cannot use object literals within contract definitions" <$ x
