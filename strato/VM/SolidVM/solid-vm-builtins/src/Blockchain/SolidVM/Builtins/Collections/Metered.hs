
module Blockchain.SolidVM.Builtins.Collections.Metered (identity, variadic, stringConcat) where

import Blockchain.SolidVM.GasInfo (MonadBuiltinGas (..))
import qualified Blockchain.SolidVM.Builtins.Collections as Original
import Blockchain.SolidVM.Builtins.Gas
import Blockchain.SolidVM.Builtins.Operations.Metered (invoke)

identity :: MonadBuiltinGas m => a -> m a
identity value = invoke 0 (pure (Original.identity value))
variadic :: MonadBuiltinGas m => [a] -> m [a]
variadic values = invoke (32 * fromIntegral (length values)) (pure (Original.variadic values))
stringConcat :: MonadBuiltinGas m => [String] -> m String
stringConcat values = chargeOperation (fromIntegral (sum (map length values))) >> pure (Original.stringConcat values)
