{-# OPTIONS -fno-warn-missing-export-lists #-}

module WaitAnyOrInterrupt where

import Control.Concurrent (myThreadId)
import Control.Exception (throwTo, AsyncException(UserInterrupt))
import System.Posix.Signals (installHandler, sigTERM, sigINT, Handler(CatchOnce))

-- | Make SIGTERM and SIGINT throw UserInterrupt to the calling thread.
--
-- Install before launching children so shutdown signals are handled before
-- the first wait.
installInterruptHandler :: IO ()
installInterruptHandler = do
  mainThread <- myThreadId
  let handler = CatchOnce $ throwTo mainThread UserInterrupt
  _ <- installHandler sigTERM handler Nothing
  _ <- installHandler sigINT handler Nothing
  return ()
