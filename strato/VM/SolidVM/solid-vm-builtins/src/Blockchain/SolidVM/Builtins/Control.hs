
module Blockchain.SolidVM.Builtins.Control (logValues, require, assert) where

import qualified Blockchain.VM.SolidException as Exception
import Control.Monad.IO.Class (MonadIO, liftIO)

-- | Print each value to the node's output.
logValues :: MonadIO m => (a -> m String) -> [a] -> m ()
logValues render = mapM_ (\value -> render value >>= liftIO . putStrLn)

require :: MonadIO m => Bool -> Maybe String -> m ()
require = Exception.require

assert :: MonadIO m => Bool -> m ()
assert = Exception.assert
