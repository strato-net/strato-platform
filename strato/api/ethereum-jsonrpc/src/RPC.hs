{-# LANGUAGE OverloadedStrings #-}

module RPC
  ( doRPC,
    doPublicRPC,
  )
where

import Commands
import qualified Data.ByteString.Lazy.Char8 as B
import Data.Maybe
import Network.JsonRpc.Server

doRPC :: B.ByteString -> IO B.ByteString
doRPC request = do
  fmap fromJust $ call methods request

-- | 'doRPC' for a request from the public /rpc endpoint. It is dispatched
-- against 'publicMethods': the parser that finds the method is then the one
-- that refuses it, whatever nginx's rpc-guard.lua read in the same body.
doPublicRPC :: B.ByteString -> IO B.ByteString
doPublicRPC request = do
  fmap fromJust $ call publicMethods request
