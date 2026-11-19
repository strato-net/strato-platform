
module Blockchain.SolidVM.Builtins.Control.Metered (require, assert) where

import Blockchain.SolidVM.GasInfo (MonadBuiltinGas (..))
import qualified Blockchain.SolidVM.Builtins.Control as Original
import Blockchain.SolidVM.Builtins.Operations.Metered (invoke)
import Blockchain.SolidVM.Builtins.Size

require :: MonadBuiltinGas m => Bool -> Maybe String -> m ()
require condition message = invoke (gasSize message) (Original.require condition message)
assert :: MonadBuiltinGas m => Bool -> m ()
assert condition = invoke 0 (Original.assert condition)
