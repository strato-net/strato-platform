{-# LANGUAGE DataKinds, TypeFamilies #-}
module SolidVM.Runtime where

import Blockchain.Data.RLP (RLPObject)
import Blockchain.SolidVM.SM (SM)
import Blockchain.Strato.Model.Address (Address)
import qualified Data.ByteString as B
import qualified Data.Text as T
import SolidVM.Core (CallKind, Dyn, SomeTy, Sig, Fn, Ty)
import qualified SolidVM.Model.Type as SVMType
import SolidVM.Model.Storable (StoragePath)

internalFrame :: T.Text -> Sig args r -> Fn args r -> Fn args r
messageSignature :: SM T.Text
messageArguments :: SM [Dyn]
callContract :: CallKind -> Address -> T.Text -> [SVMType.ArgumentOrigin] -> [Dyn] -> Maybe SomeTy -> SM [Dyn]
dynamicEquals :: Dyn -> Dyn -> SM Bool
logValues :: [Dyn] -> SM ()
encodeArguments :: Bool -> [Dyn] -> SM B.ByteString
hashInput :: [Dyn] -> SM (Either B.ByteString RLPObject)
createCode :: Maybe Dyn -> T.Text -> T.Text -> [Dyn] -> SM Address
derive :: Address -> T.Text -> T.Text -> [Dyn] -> SM Address
createContract :: T.Text -> Maybe (SM Dyn) -> SM [Dyn] -> SM Address
legacyChainedAssignment :: Ty t -> SM StoragePath -> SM StoragePath -> SM (Either StoragePath t) -> SM ()
copyStorage, copyReference :: StoragePath -> StoragePath -> SM ()
emitContractEvent :: T.Text -> T.Text -> [(T.Text, Dyn)] -> SM ()
previousBlock :: SM (Address, Address, Integer)
proposer :: SM Address
