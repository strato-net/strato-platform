{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

module SolidVM.Model.Type where

import Control.DeepSeq
import Control.Lens (mapped, (&), (?~))
import Data.Aeson hiding (Array, String)
import Data.Binary
import Data.Store (Store)
import Data.Int (Int32)
import Data.Maybe (fromMaybe)
import Data.OpenApi
import GHC.Generics
import qualified Generic.Random as GR
import SolidVM.Model.SolidString
import Test.QuickCheck
import Test.QuickCheck.Instances ()

typeAesonOptions :: Options
typeAesonOptions = defaultOptions

data Type
  = Int {signed :: Maybe Bool, bytes :: Maybe Int32}
  | String {dynamic :: Maybe Bool}
  | Bytes {dynamic :: Maybe Bool, bytes :: Maybe Int32}
  | Decimal
  | Bool
  | Address {isPayable :: Bool}
  | UnknownLabel SolidString
  | Struct {bytes :: Maybe Int32, typedef :: SolidString}
  | UserDefined {alias :: SolidString, actual :: Type}
  | Enum {bytes :: Maybe Int32, typedef :: SolidString, names :: Maybe [SolidString]}
  | Error {bytes :: Maybe Int32, typedef :: SolidString}
  | Array {entry :: Type, length :: Maybe Word}
  | Contract {typedef :: SolidString}
  | Mapping {dynamic :: Maybe Bool, key :: Type, value :: Type, keyName :: Maybe SolidString, valueName :: Maybe SolidString}
  | Variadic
  deriving (Eq, Ord, Show, Generic, NFData)

maybeEq :: Eq a => Maybe a -> Maybe a -> Bool
maybeEq a b = fromMaybe True $ (==) <$> a <*> b

typeEquals :: Type -> Type -> Bool
typeEquals (Int s1 b1) (Int s2 b2) = s1 `maybeEq` s2 && b1 `maybeEq` b2
typeEquals (String d1) (String d2) = d1 `maybeEq` d2
typeEquals (Bytes d1 b1) (Bytes d2 b2) = d1 `maybeEq` d2 && b1 `maybeEq` b2
typeEquals (Struct b1 t1) (Struct b2 t2) = b1 `maybeEq` b2 && t1 == t2
typeEquals (Array t1 l1) (Array t2 l2) = t1 `typeEquals` t2 && l1 `maybeEq` l2
typeEquals (Mapping d1 k1 v1 kn1 vn1) (Mapping d2 k2 v2 kn2 vn2) = d1 `maybeEq` d2
                                                                && k1 `typeEquals` k2
                                                                && v1 `typeEquals` v2
                                                                && kn1 `maybeEq` kn2
                                                                && vn1 `maybeEq` vn2
typeEquals t1 t2 = t1 == t2

-- ABI selectors need the original widths. SolidVM overloads only distinguish
-- signed and unsigned integers, including inside compound types.
overloadType :: Type -> Type
overloadType (Int sign _) = Int sign Nothing
overloadType (Array t n) = Array (overloadType t) n
overloadType (Mapping d k v kn vn) = Mapping d (overloadType k) (overloadType v) kn vn
overloadType (UserDefined ident t) = UserDefined ident (overloadType t)
overloadType t = t

data ArgumentOrigin = Literal | Declared Type | FromValue

acceptsBytes :: Int -> Type -> Bool
acceptsBytes size (Bytes _ width) = maybe True ((size <=) . fromIntegral) width
acceptsBytes _ Int{} = False
acceptsBytes _ _ = True

acceptsType :: Type -> Type -> Bool
acceptsType _ Variadic = True
acceptsType (Int src _) (Int dst _) = src `maybeEq` dst
acceptsType Int{} Decimal = True
acceptsType Int{} _ = False
acceptsType _ Int{} = False
acceptsType (Address payable) (Address needsPayable) = payable || not needsPayable
acceptsType String{} Bytes{} = False
acceptsType (Bytes _ a) (Bytes _ b) = case (a, b) of
  (Just n, Just m) -> n <= m
  _ -> a == b
acceptsType (Array src n) (Array dst m) = n == m && typeEquals (overloadType src) (overloadType dst)
acceptsType _ _ = True

matchesParameters :: [Type -> Bool] -> [Type] -> Bool
matchesParameters _ [Variadic] = True
matchesParameters [] [] = True
matchesParameters (a:as) (t:ts) = a t && matchesParameters as ts
matchesParameters _ _ = False

instance Binary Type

-- Generic path: makeStore's ConstSize detection loops on directly self-recursive types.
instance Store Type

instance ToJSON Type where
  toJSON = genericToJSON typeAesonOptions {omitNothingFields = True}

instance FromJSON Type where
  parseJSON = genericParseJSON typeAesonOptions {omitNothingFields = True}

instance Arbitrary Type where arbitrary = GR.genericArbitrary GR.uniform

instance ToSchema Type where
  declareNamedSchema proxy =
    genericDeclareNamedSchema defaultSchemaOptions proxy
      & mapped . name ?~ "Solidity type"
      & mapped . schema . description ?~ "Represents a soldity type"
      & mapped . schema . example ?~ toJSON Address {isPayable = False}
