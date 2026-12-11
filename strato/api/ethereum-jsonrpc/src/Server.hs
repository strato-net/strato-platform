{-# LANGUAGE OverloadedStrings #-}

module Server
  ( startServer,
  )
where

import Control.Monad.Composable.Base (runEff)
import Blaze.ByteString.Builder (copyByteString)
import qualified Data.ByteString as BS
import Blockchain.EthConf (apiConfig, apiListenAddress, ethConf, jsonRpcPort, runStreamMConfigured, vmConfig, vmQueryOnly)
import Control.Monad.Composable.Streaming (createTopicAndWait)
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BLC
import qualified Data.CaseInsensitive as CI
import Data.String (fromString)
import Network.HTTP.Types (status200, status204)
import Network.Wai
import Network.Wai.Handler.Warp
import Strato.Tracing (initTracing)
import Strato.Tracing.Wai (tracingMiddleware)
import System.IO (hSetBuffering, stdout, BufferMode(LineBuffering))

import RPC
import ResponseDispatcher (startResponseDispatcher)

startServer :: IO ()
startServer = do
  hSetBuffering stdout LineBuffering
  let host = apiListenAddress $ apiConfig ethConf
  -- The vm-runner reply path, unless this tier has no consensus VM to ask
  -- (vmQueryOnly): one consumer of the response topic for the whole
  -- process; request handlers register for their reply by id (see
  -- ResponseDispatcher).
  if vmQueryOnly (vmConfig ethConf)
    then putStrLn "vm-query only: not opening the vm-runner reply path"
    else do
      runEff $ runStreamMConfigured "ethereum-jsonrpc" $ createTopicAndWait "jsonrpcresponse"
      startResponseDispatcher
  putStrLn $ "Listening on " ++ host ++ ":" ++ show jsonRpcPort
  -- debug_* traces and simulations can exceed Warp's 30s default timeout
  initTracing "ethereum-jsonrpc"
  runSettings (setHost (fromString host) $ setPort jsonRpcPort $ setTimeout 150 defaultSettings) (tracingMiddleware "ethereum-jsonrpc" app)

corsHeaders :: [(CI.CI BS.ByteString, BS.ByteString)]
corsHeaders =
  [ ("Access-Control-Allow-Origin", "*")
  , ("Access-Control-Allow-Methods", "POST, GET, OPTIONS")
  , ("Access-Control-Allow-Headers", "Content-Type")
  , ("Content-Type", "application/json")
  ]

app :: Request -> (Response -> IO ResponseReceived) -> IO ResponseReceived
app req respond
  | requestMethod req == "OPTIONS" = 
      respond $ responseLBS status204 corsHeaders ""
  | otherwise = do
      body <- strictRequestBody req
      putStrLn $ show (remoteHost req) ++ " >>> " ++ BLC.unpack body

      -- nginx sets this header on the requests of its /rpc location, unless
      -- the node runs with --publicStratoRpc.
      let guarded = any ((== "X-Strato-Rpc-Guard") . fst) $ requestHeaders req
      response <- (if guarded then doPublicRPC else doRPC) body

      putStrLn $ show (remoteHost req) ++ " <<< " ++ BLC.unpack response
      respond $
        responseBuilder status200 corsHeaders $ copyByteString $ BL.toStrict response
