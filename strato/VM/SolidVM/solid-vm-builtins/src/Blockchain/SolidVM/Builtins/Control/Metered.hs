
module Blockchain.SolidVM.Builtins.Control.Metered (logValues, require, assert) where

import Blockchain.SolidVM.GasInfo (MonadBuiltinGas (..))
import qualified Blockchain.SolidVM.Builtins.Control as Original
import Blockchain.SolidVM.Builtins.Operations.Metered (invoke)
import Blockchain.SolidVM.Builtins.Size
import Blockchain.SolidVM.Builtins.Size.Values (chargeNested, valueSize)
import SolidVM.Model.Value (Value)

logValues :: MonadBuiltinGas m => (Value -> m String) -> [Value] -> m ()
logValues render values = do
  mapM_ chargeNested values
  invoke (sum (map valueSize values)) (Original.logValues render values)

require :: MonadBuiltinGas m => Bool -> Maybe String -> m ()
require condition message = invoke (gasSize message) (Original.require condition message)
assert :: MonadBuiltinGas m => Bool -> m ()
assert condition = invoke 0 (Original.assert condition)
