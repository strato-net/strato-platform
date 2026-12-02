
module Blockchain.SolidVM.Builtins.Control (require, assert) where

import qualified Blockchain.VM.SolidException as Exception
import Control.Monad.IO.Class (MonadIO)

require :: MonadIO m => Bool -> Maybe String -> m ()
require = Exception.require

assert :: MonadIO m => Bool -> m ()
assert = Exception.assert
