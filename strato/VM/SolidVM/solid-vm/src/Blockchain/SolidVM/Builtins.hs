{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}

{-# OPTIONS_GHC -Wno-orphans #-}

module Blockchain.SolidVM.Builtins
  ( -- * Monadic ABI functions (need MonadSM)
    encodeDynamicValue,
    abiEncode,
    abiEncodePacked,

    push,
    logValues,
    module Blockchain.SolidVM.Builtins.Crypto,
  )
where

import Blockchain.SolidVM.Builtins.Crypto
import Blockchain.SolidVM.Builtins.Operations.Metered (invoke, memoryPush)
import Blockchain.SolidVM.Builtins.Size.Values (chargeCopy, chargeNested, valueSize)
import Blockchain.SolidVM.SetGet
import Blockchain.SolidVM.SM
import Blockchain.SolidVM.Builtins.ABI.Values (encodeDynamicValue)
import Blockchain.SolidVM.Builtins.ABI.Values.Metered
import Blockchain.VM.SolidException (SolidException (InvalidArguments))
import Control.Exception (throw)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString.Char8 as BC
import Text.Format (format)
import qualified Data.Vector as V
import qualified SolidVM.Model.Storable as MS
import SolidVM.Model.Value

-- Pushes a new value to an array and returns the length of the new array
push :: MonadSM m => Value -> Maybe Variable -> ValList -> m Variable
push array variable values = mapM_ chargeCopy values >> memoryPush memoryLength >> pushValue array variable values
  where
    memoryLength = case array of
      SArray _ elements -> V.length elements
      _ -> 0

pushValue :: MonadSM m => Value -> Maybe Variable -> ValList -> m Variable
pushValue (SReference apt) _ vals = do
  let av = case vals of
             [] -> SNULL
             (a:_) -> a
      lenPath = apt `MS.snoc` MS.Field "length"
  len <- fromIntegral <$> getInt (Constant $ SReference lenPath)
  setVar (Constant $ SReference lenPath) (SInteger $ fromIntegral (len + 1 :: Int))
  setVar (Constant $ SReference $ apt `MS.snoc` MS.Index (BC.pack $ show len)) av
  pure $ Constant (SInteger $ fromIntegral (len + 1))
pushValue (SArray t vec) (Just variable) vals | mutable variable = do
  let av = case vals of
             [] -> SNULL
             (a:_) -> a
  newVar <- createVar =<< enforceUnsignedType t =<< inMemory (Just t) av
  let newArr = V.snoc vec newVar
  setVar variable (SArray t newArr)
  pure $ Constant (SInteger $ fromIntegral $ V.length newArr)
  where
    mutable (Variable _ _) = True
    mutable (TypedVariable _ inner) = mutable inner
    mutable _ = False
pushValue v mv argVals = throw (InvalidArguments "push" (format (renderValueShallow v, mv, map renderValueShallow argVals)))

-- | Print each value to the node's output.
logValues :: MonadSM m => ValList -> m ()
logValues values = mapM_ chargeNested values >> invoke (sum (map valueSize values)) (mapM_ (\value -> forceValue value >>= showSM >>= liftIO . putStrLn) values)
