{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

module Blockchain.SolidVM.Builtins.Contracts (payable, selfdestruct, checkCreation, creationAddress, createdAddress, contractCast, contractCode) where

import Blockchain.Data.ExecResults (ExecResults, erException, erNewContractAddress)
import Blockchain.SolidVM.Exception (SolidException (InternalError, InvalidArguments, InvalidWrite))
import Control.Exception (displayException, throw)
import BlockApps.Logging (MonadLogger)
import qualified Blockchain.SolidVM.Environment as Env
import Control.Monad (when)
import Control.Monad.IO.Class (MonadIO)
import Text.Format (format)
import SolidVM.Model.Value (Value (..), ValList, renderValueShallow)
import Blockchain.VMContext (getNewAddress, getNewAddressWithSalt)
import Data.Maybe (fromMaybe)
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Keccak256
import Blockchain.Data.AddressStateDB
import Blockchain.DB.AddressStateDB (HasAccountDB)
import Blockchain.DB.StorageDB (HasMemStorageDB)
import Blockchain.DB.ModifyStateDB (pay)
import Blockchain.SolidVM.SM (CallInfo, getCurrentAddress, purgeStorageOnCommit, readOnly, rlpForkValues)
import qualified Control.Monad.Change.Alter as A
import qualified Control.Monad.Change.Modify as Mod

payable :: Address -> (Address, Bool)
payable address = (address, True)

selfdestruct :: (Mod.Modifiable [CallInfo] m, HasAccountDB m, HasMemStorageDB m) => Address -> m Bool
selfdestruct recipient = do
  frames <- Mod.get (Mod.Proxy @[CallInfo])
  when (any readOnly $ take 1 frames) $ throw (InvalidWrite "Invalid selfdestruct during read-only access" (show recipient))
  contract <- getCurrentAddress
  amount <- addressStateBalance <$> A.lookupWithDefault (A.Proxy @AddressState) contract
  A.adjustWithDefault_ (A.Proxy @AddressState) contract $ \state ->
    pure state {addressStateCodeHash = SolidVMCode "Code_0" (unsafeCreateKeccak256FromWord256 0)}
  sent <- pay "selfdestruct function" contract recipient amount
  purgeStorageOnCommit contract
  pure sent

-- | What must hold before a contract is created: a name, a source, and a
-- call that may write.
checkCreation :: Mod.Modifiable [CallInfo] m => Maybe Value -> String -> String -> ValList -> m ()
checkCreation salt name source args
  | null name || null source = throw (InvalidArguments
      ("The contract name and src arguments for the " ++ maybe "create" (const "create2") salt ++ " function should not be empty")
      (format (map renderValueShallow (maybe [] (: []) salt ++ [SString name, SString source] ++ args))))
  | otherwise = do
      frames <- Mod.get (Mod.Proxy @[CallInfo])
      when (any readOnly $ take 1 frames) $ throw (InvalidWrite "Invalid contract creation during read-only access" name)

-- | The address a contract created by this creator gets: the creator's next
-- one, or the one its salt, name and arguments fix.
creationAddress :: (MonadIO m, MonadLogger m, HasAccountDB m, Mod.Accessible Env.Environment m) => Maybe Value -> Address -> Keccak256 -> String -> ValList -> m Address
creationAddress salt creator hsh name args = case salt of
  Nothing -> getNewAddress creator
  Just value -> getNewAddressWithSalt creator value hsh =<< rlpForkValues (SString name : args)

-- | The address of the contract a constructor run created.
createdAddress :: ExecResults -> Address
createdAddress result = fromMaybe (throw (InternalError ("a call to create did not create an address: " ++ (maybe "no VM exception" (either displayException displayException) $ erException result)))) (erNewContractAddress result)

contractCast :: a -> a
contractCast = id

contractCode :: [String] -> String
contractCode = unlines
