{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TypeApplications  #-}

module Commands
  ( methods,
    publicMethods,
  )
where

import Control.Monad.Composable.Base (runEff)
import Binary
import CallTrace (BlockTrace(..), mkCallFrame)
import EthBlock (EthBlock(..), txToEthValue)
import EthLog (EthLog, eventRowToLogMaybe, ethLogsBloom, matchesTopics)
import Blockchain.Data.LogsBloom (emptyLogsBloom)
import TransactionReceipt (TransactionReceipt, EthHex(..), mkTransactionReceipt, transactionIndex, walletGasEstimate)
import ResponseDispatcher (withPendingResponse)
import Strato.Version (stratoVersion)
import Blockchain.CommunicationConduit (ethVersion)
import Blockchain.EthConf (runStreamMPooled, ethConf)
import qualified Blockchain.EthConf.Model as EthConf
import Blockchain.EthConf.Model (networkConfig, networkID, contractsConfig, nativeTokenAddress, stratoGasForkBlock)
import Blockchain.Data.Block (Block, blockBlockData, blockReceiptTransactions)
import qualified Blockchain.Strato.Model.Class as Class
import Blockchain.Data.AddressStateDB (AddressState (..), blankAddressState, codePtrToSHA)
import Blockchain.Data.BlockHeader (BlockHeader (..), clearBlockSignatures, getBlockSignatures)
import Blockchain.Data.DataDefs (AddressStateRef (..), TransactionResult(..))
import Blockchain.Data.RLP (RLPObject (..), rlpDecode, rlpDeserialize, rlpEncode, rlpSerialize)
import Blockchain.Strato.Model.Secp256k1 (exportSignature)
import Data.Aeson (ToJSON(..), (.=), object)
import Blockchain.Data.Transaction (Transaction(..), transactionHash, txAndTime2RawTX)
import Blockchain.Data.TXOrigin (TXOrigin(API))
import Blockchain.Model.JsonBlock (AddressStateRef' (..), Block', RawTransaction'(..), Transaction'(..), bPrimeToB)
import Blockchain.Sequencer.CallSpec (CallSpec(..), TraceOptions(..), TxCreateObject(..), TxFuncCallObject(..))
import Blockchain.Sequencer.Event (JsonRpcCommand(..), JsonRpcResponse(..), VmTask(..))
import Blockchain.Sequencer.Kafka (writeSeqVmTasks)
import Blockchain.Sequencer.StateProof (StateProof (..), StorageProof (..))
import Blockchain.Strato.Model.Address (Address(..), addressToHex)
import Blockchain.Strato.Model.Keccak256 (Keccak256, hash, keccak256FromHex, keccak256ToByteString, keccak256ToHex)
import Blockchain.Strato.Model.StateRoot (StateRoot (..), unboxStateRoot)
import Text.Format (format)
import Control.Exception (SomeException, evaluate, throwIO, try)
import Control.Monad (unless, void, when, zipWithM)
import Control.Monad.IO.Class
import Control.Concurrent.MVar (takeMVar)
import Control.Monad.Except
import Blockchain.Sequencer.HexData (HexData(..))
import qualified Blockchain.Sequencer.TxCallObject as TxCall
import Blockchain.Sequencer.TxCallObject (TxCallObject(..))
import qualified Handlers.AccountInfo as Accounts
import qualified Handlers.Transaction as Tx
import qualified Handlers.BlkLast as BlkLast
import qualified Handlers.Block as Blocks
import qualified Handlers.Receipts as Receipts
import qualified Handlers.TransactionResult as TxResults
import System.Random (randomRIO)
import GHC.Clock (getMonotonicTimeNSec)
import System.Timeout (timeout)
import qualified Data.Binary as Bin
import qualified Data.ByteString as B
import qualified Data.ByteString.Base16 as B16
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (UTCTime(..))
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import Data.Char (toLower)
import Data.Word (Word64)
import Data.List (find, findIndex, intercalate, isPrefixOf)
import Data.Maybe (catMaybes, fromMaybe, isJust)
import qualified Data.Map as M
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8)
import Data.Source.Map (deserializeSourceMap, sourceBlob)
import Data.Aeson (FromJSON(..), Value(..), decodeStrict, withObject, (.:), (.:?), (.!=))
import qualified Data.Aeson as Ae
import GHC.Generics (Generic)
import Network.JsonRpc.Server
import Numeric (showHex)
import Prelude
import LocalApi (formatClientError, runLocal, sharedManager)
import Network.HTTP.Client (RequestBody (..), httpLbs, method, parseRequest, requestBody, requestHeaders, responseBody, responseStatus, responseTimeout, responseTimeoutMicro)
import Network.HTTP.Types (statusCode)
import qualified Strato.Tracing as Tr
import SqlState (NativeBalance (..), effectiveNativeBalanceFromSql, feeQuoteFromSql, nativeToken, storageAtFromSql)
import Control.Monad.Composable.CodeDB (EventRow (..), runCodeDBM, lookupCode, queryEvents, queryEventsByTxHash)

type Server = IO

protocolVersion :: Integer
protocolVersion = fromIntegral ethVersion


methods :: [Method Server]
methods =
  [ rpc_modules,
    web3_clientVersion,
    web3_sha3,
    net_version,
    net_peerCount,
    net_listening,
    eth_chainId,
    eth_protocolVersion,
    eth_syncing,
    eth_coinbase,
    eth_mining,
    eth_hashrate,
    eth_gasPrice,
    eth_maxPriorityFeePerGas,
    eth_accounts,
    eth_blockNumber,
    eth_getBalance,
    eth_getStorageAt,
    eth_getProof,
    eth_getTransactionCount,
    eth_getBlockTransactionCountByHash,
    eth_getBlockTransactionCountByNumber,
    eth_getUncleCountByBlockHash,
    eth_getUncleCountByBlockNumber,
    eth_getCode,
    eth_sign,
    eth_sendTransaction,
    eth_sendRawTransaction,
    eth_call,
    strato_getFinalizedHeader,
    strato_getReceiptProof,
    strato_getStateProof,
    strato_simulateV1,
    strato_traceCall,
    strato_traceTransaction,
    strato_traceBlock,
    strato_traceBlockByHash,
    strato_traceBlockByNumber,
    eth_estimateGas,
    eth_getBlockByHash,
    eth_getBlockByNumber,
    eth_getTransactionByHash,
    eth_getTransactionByBlockHashAndIndex,
    eth_getTransactionByBlockNumberAndIndex,
    eth_getTransactionReceipt,
    eth_getBlockReceipts,
    eth_getUncleByBlockHashAndIndex,
    eth_getUncleByBlockNumberAndIndex,
    eth_getCompilers,
    eth_compileLLL,
    eth_compileSolidity,
    eth_compileSerpent,
    eth_newFilter,
    eth_newBlockFilter,
    eth_newPendingTransactionFilter,
    eth_uninstallFilter,
    eth_getFilterChanges,
    eth_getFilterLogs,
    eth_getLogs,
    eth_getWork,
    eth_submitWork,
    eth_submitHashrate,
    debug_traceBlockByHash
  ]

-- | The methods of the public /rpc endpoint: all but the strato_* namespace,
-- the rule of nginx's rpc-guard.lua.
publicMethods :: [Method Server]
publicMethods = [m | m@(Method name _) <- methods, not ("strato_" `T.isPrefixOf` name)]

rpc_modules :: Method Server
rpc_modules = flip (toMethod "rpc_modules") () $ do
  liftIO $
    return $
      M.fromList
        [ ("admin" :: String, "1.0" :: String),
          ("debug", "1.0"),
          ("eth", "1.0"),
          ("miner", "1.0"),
          ("net", "1.0"),
          ("personal", "1.0"),
          ("rpc", "1.0"),
          ("strato", "1.0"),
          ("txpool", "1.0"),
          ("web3", "1.0")
        ]

web3_clientVersion :: Method Server
web3_clientVersion = flip (toMethod "web3_clientVersion") () $ do
  liftIO $ return $ "STRATO/v" ++ stratoVersion ++ "/linux/Haskell"

net_version :: Method Server
net_version = flip (toMethod "net_version") () $ do
  liftIO $ return $ show $ networkID $ networkConfig ethConf

eth_chainId :: Method Server
eth_chainId = flip (toMethod "eth_chainId") () $ do
  liftIO $ return $ "0x" ++ showHex (EthConf.chainId $ networkConfig ethConf) ""

web3_sha3 :: Method Server
web3_sha3 = toMethod "web3_sha3" f (Required "value" :+: ())
  where
    f :: String -> RpcResult Server String
    f val = do
      case strToByteString val of
        Left err -> throwError $ rpcError (-32602) $ T.pack err
        Right bytes ->
          return $ "0x" ++ BC.unpack (B16.encode $ keccak256ToByteString $ hash bytes)

net_peerCount :: Method Server
net_peerCount = toMethod "net_peerCount" f ()
  where
    f :: RpcResult Server String
    f = return "0x0"

net_listening :: Method Server
net_listening = toMethod "net_listening" f ()
  where
    f :: RpcResult Server Bool
    f = return True

eth_protocolVersion :: Method Server
eth_protocolVersion = toMethod "eth_protocolVersion" f ()
  where
    f :: RpcResult Server String
    f = return $ show protocolVersion

eth_syncing :: Method Server
eth_syncing = toMethod "eth_syncing" f ()
  where
    f :: RpcResult Server Bool
    f = return False

eth_coinbase :: Method Server
eth_coinbase = toMethod "eth_coinbase" f ()
  where
    f :: RpcResult Server String
    f = return "0x0000000000000000000000000000000000000000"

eth_mining :: Method Server
eth_mining = toMethod "eth_mining" f ()
  where
    f :: RpcResult Server Bool
    f = return False

eth_hashrate :: Method Server
eth_hashrate = toMethod "eth_hashrate" f ()
  where
    f :: RpcResult Server String
    f = return "0x0"

-- | The flat fee of DeciderState's own payFees: 0.01 USDST, the native
-- currency before the STRATO-gas fork.
legacyFee :: Integer
legacyFee = 10000000000000000

-- | A selector call against the latest state on vm-runner: the raw return
-- data, or Nothing when the call fails.
callVmRaw :: String -> Address -> B.ByteString -> RpcResult Server (Maybe B.ByteString)
callVmRaw label to calldata = do
  rpcId <- mkRpcId label
  resp <- liftIO $ callVM $ JRCCall txObj rpcId "latest"
  return $ case resp of
    Success _ result -> Just result
    _ -> Nothing
  where
    txObj = TxCallObject
      { TxCall.from = Address 0
      , TxCall.to = Just to
      , TxCall.gas = "0x0"
      , TxCall.gasPrice = "0x0"
      , TxCall.value = "0x0"
      , TxCall.data_ = HexData calldata
      }

-- | The i-th 32-byte word of ABI return data as an unsigned integer.
wordAt :: Int -> B.ByteString -> Integer
wordAt i = B.foldl' (\acc b -> acc * 256 + fromIntegral b) 0 . B.take 32 . B.drop (32 * i)

-- The platform charges one flat fee per transaction and ignores the gas fields,
-- so wallets are quoted that fee spread across the fixed gas estimate, rounding
-- up: the STRATO fee the installed FeeRouter froze for the current block, or
-- 0.01 USDST where DeciderState still runs its own legacy payFees.
-- | The flat per-transaction fee spread over the fixed billable gas units,
-- rounded up: the installed fee implementation's frozen quote for the current
-- block, or the legacy 0.01 USDST where the implementation keeps no quote.
feePerGas :: RpcResult Server Integer
feePerGas = do
  fromSql <- liftIO feeQuoteFromSql
  fee <- case fromSql of
    Right quote -> return $ fromMaybe legacyFee quote
    Left why -> do
      liftIO . putStrLn $ "feePerGas: falling back to vm-runner: " ++ why
      viaVm
  return $ (fee + walletGasEstimate - 1) `div` walletGasEstimate
  where
    -- DeciderState.getImplContract(), then stratoFeeQuote() on what it names;
    -- an implementation without a quote is the legacy one.
    viaVm :: RpcResult Server Integer
    viaVm = do
      impl <- callVmRaw "eth_gasPrice_impl" (Address 0xDEC1DE02) (selector "56557016")
      quote <- case impl of
        Just w | B.length w == 32 -> callVmRaw "eth_gasPrice_quote" (Address $ fromInteger $ wordAt 0 w) (selector "462d073f")
        _ -> return Nothing
      return $ case quote of
        Just w | B.length w == 96, wordAt 0 w > 0 -> wordAt 0 w
        _ -> legacyFee

    selector hex = either (const B.empty) id (B16.decode hex)

eth_gasPrice :: Method Server
eth_gasPrice = toMethod "eth_gasPrice" f ()
  where
    f :: RpcResult Server String
    f = (\fee -> "0x" ++ showHex fee "") <$> feePerGas

-- | The whole per-unit price is the base fee (see 'blockBaseFee'); no tip.
eth_maxPriorityFeePerGas :: Method Server
eth_maxPriorityFeePerGas = toMethod "eth_maxPriorityFeePerGas" f ()
  where
    f :: RpcResult Server String
    f = return "0x0"

-- | From the STRATO-gas fork a block carries a base fee, which is what makes
-- wallets send type-2 envelopes; before it there is none, so they keep
-- sending legacy ones. Historical blocks answer for their own height.
blockBaseFee :: Block' -> RpcResult Server (Maybe Integer)
blockBaseFee blk
  | getBlockNumber blk >= stratoGasForkBlock (EthConf.network $ networkConfig ethConf) = Just <$> feePerGas
  | otherwise = return Nothing

eth_accounts :: Method Server
eth_accounts = toMethod "eth_accounts" f ()
  where
    f :: RpcResult Server [Address]
    f = return []

----------------

getBlockNumber :: Block' -> Integer
getBlockNumber = number . blockBlockData . bPrimeToB

eth_blockNumber :: Method Server
eth_blockNumber = toMethod "eth_blockNumber" f ()
  where
    f :: RpcResult Server String
    f = do
      response <- liftIO $ runLocal $ BlkLast.getBlkLastClient 1
      case response of
        Right (blk : _) -> return $ "0x" ++ showHex (getBlockNumber blk) ""
        Right [] -> throwError $ rpcError (-32603) "empty block list from server"
        Left err -> throwError $ rpcError (-32603) $ formatClientError err

----------------

-- | Response-topic correlation ids must be unique across concurrent
-- requests: two clients simulating identical payloads would otherwise match
-- each other's responses. The prefix is kept for log readability.
mkRpcId :: MonadIO m => String -> m String
mkRpcId prefix = do
  n <- liftIO $ randomRIO (0, maxBound :: Word64)
  return $ prefix ++ "_" ++ showHex n ""

callVM :: JsonRpcCommand -> IO JsonRpcResponse
callVM = callVM' 30000000

-- | strato_trace* and strato_simulateV1 replay or trace whole executions, so
-- they get a much longer deadline than plain calls.
debugCallTimeout :: Int
debugCallTimeout = 120000000

callVM' :: Int -> JsonRpcCommand -> IO JsonRpcResponse
callVM' waitMicros c = do
  putStrLn $ "callVM: " ++ show (jrcId c)
  let vmc = EthConf.vmConfig ethConf
      urls = EthConf.vmQueryUrls vmc
      -- A tier without a consensus VM: the mirror answers or nobody does.
      only = EthConf.vmQueryOnly vmc
  if null urls || not (routableToVmQuery c)
    then
      if only
        then pure $ Error (jrcId c) "vm-query: this command needs the consensus VM's own state (a trie proof or a block replay), which this tier does not serve"
        else callVmRunner waitMicros c
    else do
      started <- getMonotonicTimeNSec
      -- The instances are tried in order; one that cannot be reached (or
      -- fails outright) hands the command to the next. A decline is final:
      -- every instance holds the same mirror and would decline too.
      answer <- tryInstances urls []
      -- The fallback gets what is left of the deadline, so a slow mirror
      -- plus the consensus VM cannot take twice the wait (and outlive the
      -- HTTP server's own timeout).
      let remaining = do
            now <- getMonotonicTimeNSec
            pure $ max 0 (waitMicros - fromIntegral ((now - started) `div` 1000))
      case answer of
        Right (Error _ msg) | "vm-query:" `isPrefixOf` msg ->
          if only
            then pure $ Error (jrcId c) msg
            else do
              putStrLn $ "callVM: vm-query declined " ++ show (jrcId c) ++ " (" ++ msg ++ "), using vm-runner"
              remaining >>= \left -> callVmRunner left c
        Right resp -> pure resp
        Left failures ->
          if only
            then pure $ Error (jrcId c) ("vm-query: no instance reachable (" ++ intercalate "; " failures ++ ")")
            else do
              putStrLn $ "callVM: vm-query unreachable for " ++ show (jrcId c) ++ " (" ++ intercalate "; " failures ++ "), using vm-runner"
              remaining >>= \left -> callVmRunner left c
  where
    tryInstances [] failures = pure (Left (reverse failures))
    tryInstances (url : rest) failures = do
      r <- try (callVmQuery url waitMicros c) :: IO (Either SomeException JsonRpcResponse)
      case r of
        Right resp -> pure (Right resp)
        Left e -> do
          putStrLn $ "callVM: vm-query at " ++ url ++ " unreachable for " ++ show (jrcId c) ++ ": " ++ show e
          tryInstances rest ((url ++ ": " ++ show e) : failures)

-- | The read commands the mirror can serve; the rest never leave the queue path.
routableToVmQuery :: JsonRpcCommand -> Bool
routableToVmQuery = \case
  JRCCall {} -> True
  JRCCallV2 {} -> True
  JRCTraceCall {} -> True
  JRCSimulate {} -> True
  _ -> False

-- | POST the command to vm-query as the same bytes the queue would carry,
-- with the request's trace so the service's span nests under this one.
callVmQuery :: String -> Int -> JsonRpcCommand -> IO JsonRpcResponse
callVmQuery url waitMicros c = do
  initial <- parseRequest (url ++ "/command")
  ctx <- Tr.currentRequestContext
  let req =
        initial
          { method = "POST",
            requestHeaders = [("Content-Type", "application/octet-stream")] ++ maybe [] (\t -> [("traceparent", Tr.renderTraceparent t)]) ctx,
            requestBody = RequestBodyLBS (Bin.encode c),
            responseTimeout = responseTimeoutMicro waitMicros
          }
  resp <- httpLbs req sharedManager
  -- An instance that sheds (503) or fails is unreachable for this command,
  -- so the caller moves on to the next one; only a 200 carries an answer.
  let code = statusCode (responseStatus resp)
  unless (code >= 200 && code < 300) . throwIO . userError $ "vm-query at " ++ url ++ " answered HTTP " ++ show code
  case Bin.decodeOrFail (responseBody resp) of
    Right (_, _, r) -> pure r
    Left (_, _, err) -> pure $ Error (jrcId c) ("vm-query: undecodable response: " ++ err)

callVmRunner :: Int -> JsonRpcCommand -> IO JsonRpcResponse
callVmRunner waitMicros c = do
  -- Register for the response first, then submit the command. The response
  -- topic has a single consumer per process (see ResponseDispatcher) that
  -- fills the slot registered under the request id; waiting here does not
  -- touch the topic, so concurrent requests cannot consume each other's
  -- replies.
  result <- withPendingResponse (jrcId c) $ \slot ->
    timeout waitMicros $ do
      void . runEff $ runStreamMPooled "ethereum-jsonrpc" $ writeSeqVmTasks [VmJsonRpcCommand c]
      takeMVar slot
  return $ case result of
    Just val -> Bin.decode (BL.fromStrict val)
    Nothing -> Error (jrcId c) "timeout waiting for vm-runner response"

eth_getBalance :: Method Server
eth_getBalance = toMethod "eth_getBalance" f (Required "address" :+: Required "blockString" :+: ())
  where
    balanceOfSelector = "70a08231"

    f :: Address -> String -> RpcResult Server String
    f addr _blockString = do
      -- Served from the SQL state mirror (latest block); the vm-runner round
      -- trip remains only as a fallback for chains the mirror cannot answer.
      -- The mirror value is the effective STRATO balance (native STRATO plus
      -- USDST and Vouchers valued in STRATO at the fee system's per-block quote),
      -- so a wallet's affordability check counts every token that can pay gas.
      fromSql <- liftIO $ effectiveNativeBalanceFromSql addr
      case fromSql of
        NativeBalance n -> return $ "0x" ++ showHex n ""
        NativeBalanceUnavailable why -> do
          liftIO . putStrLn $ "eth_getBalance: falling back to vm-runner: " ++ why
          viaVm addr

    viaVm :: Address -> RpcResult Server String
    viaVm addr = do
          -- With strato-api unreachable the fork state is unknown as well; the
          -- configured (pre-fork) token is the best guess.
          nativeAddr <- liftIO $ either (const $ nativeTokenAddress (contractsConfig ethConf)) id <$> nativeToken
          let calldata = either (const B.empty) id $
                B16.decode (balanceOfSelector <> BC.replicate 24 '0' <> addressToHex addr)
          resp <- callVmRaw ("eth_getBalance_" ++ showHex addr "") nativeAddr calldata
          return $ case resp of
            Just result | B.length result == 32 -> "0x" ++ showHex (wordAt 0 result) ""
            _ -> "0x0"

eth_getCode :: Method Server
eth_getCode = toMethod "eth_getCode" f (Required "address" :+: Required "block" :+: ())
  where
    f :: String -> String -> RpcResult Server String
    f addressString _blockString = case strToAddress addressString of
      Left _ -> return "0x"
      Right addr -> do
        response <- liftIO $ runLocal $
          Accounts.getAccountsFilter Accounts.accountsFilterParams {Accounts._qaAddress = Just addr}
        case response of
          Right (AddressStateRef' account : _) ->
            case addressStateRefCodeHash account of
              Just codeHash -> do
                source <- runCodeDBM $ lookupCode codeHash
                return $ maybe "0x" (bytesToHex . encodeUtf8 . sourceBlob . deserializeSourceMap) source
              Nothing -> return "0x"
          _ -> return "0x"

eth_getTransactionCount :: Method Server
eth_getTransactionCount = toMethod "eth_getTransactionCount" f (Required "address" :+: Required "block" :+: ())
  where
    f :: String -> String -> RpcResult Server String
    f addressString _blockString = case strToAddress addressString of
      Left _ -> return "0x0"
      Right addr -> do
        response <- liftIO $ runLocal $
          Accounts.getAccountsFilter Accounts.accountsFilterParams {Accounts._qaAddress = Just addr}
        case response of
          Right (AddressStateRef' account : _) ->
            return $ "0x" ++ showHex (addressStateRefNonce account) ""
          _ -> return "0x0"

eth_getStorageAt :: Method Server
eth_getStorageAt = toMethod "eth_getStorageAt" f (Required "address" :+: Required "key" :+: Required "block" :+: ())
  where
    f :: String -> String -> String -> RpcResult Server String
    f addressString key _blockString = case strToAddress addressString of
      Left err -> throwError $ rpcError (-32602) (T.pack err)
      Right addr -> do
        -- Served from the SQL state mirror (latest block). The key is an EVM
        -- slot or, as a STRATO extension, a SolidVM storage path.
        r <- liftIO $ storageAtFromSql addr key
        case r of
          Right word -> return word
          Left err -> throwError $ rpcError (-32000) (T.pack err)

-- | Ask the VM for Merkle-Patricia proofs of an account and of raw (unhashed)
-- keys of its storage against a state root. The VM answers between blocks, so
-- the number of keys per request is capped.
getStateProof :: StateRoot -> Address -> [HexData] -> RpcResult Server StateProof
getStateProof sr addr keys = do
  when (length keys > maxProofKeys) . throwError $
    rpcError (-32602) (T.pack $ "too many storage keys (max " ++ show maxProofKeys ++ ")")
  rpcId <- mkRpcId $ "getStateProof_" ++ showHex addr ""
  resp <- liftIO . callVM $ JRCGetProof sr addr (map unHexData keys) rpcId
  v <- decodeTraceResponse resp
  case Ae.fromJSON v of
    Ae.Success proof -> return proof
    Ae.Error e -> throwError $ rpcError (-32603) (T.pack $ "bad proof payload: " ++ e)

maxProofKeys :: Int
maxProofKeys = 256

-- | EIP-1186 account and storage proofs against the state root of a block
-- (a tag, a hex number, or a block hash). STRATO storage keys are not 32-byte
-- slots: a storage key is the hex of the raw key bytes (for SolidVM, the ASCII
-- storage path, e.g. @balances[deadbeef...]@), and its trie key is the
-- keccak256 of those bytes. A storage @value@ is the leaf's RLP item as stored
-- (@0x@ when the key is absent); absent keys and accounts get exclusion proofs.
eth_getProof :: Method Server
eth_getProof = toMethod "eth_getProof" f (Required "address" :+: Required "storageKeys" :+: Optional "blockTag" "latest" :+: ())
  where
    f :: Address -> [HexData] -> String -> RpcResult Server Value
    f addr keys blockTag = do
      mBlk <- liftIO $ (if length blockTag == 66 then fetchBlockByHash else fetchBlockByNumber) blockTag
      blk <- maybe (throwError $ rpcError (-32602) (T.pack $ "block not found: " ++ blockTag)) return mBlk
      proof <- getStateProof (stateRoot . blockBlockData $ bPrimeToB blk) addr keys
      let account = maybe blankAddressState (rlpDecode . rlpDeserialize . unHexData) (stpAccountLeaf proof)
      return $ object
        [ "address" .= EthHex addr,
          "accountProof" .= stpAccountProof proof,
          "balance" .= EthHex (addressStateBalance account),
          "codeHash" .= EthHex (codePtrToSHA $ addressStateCodeHash account),
          "nonce" .= EthHex (addressStateNonce account),
          "storageHash" .= HexData (unboxStateRoot $ addressStateContractRoot account),
          "storageProof"
            .= [ object ["key" .= spKey sp, "value" .= fromMaybe (HexData B.empty) (spValue sp), "proof" .= spProof sp]
                 | sp <- stpStorage proof
               ]
        ]

eth_call :: Method Server
eth_call = toMethod "eth_call" f (Required "txObject" :+: Optional "blockTag" "latest" :+: ())
  where
    f :: CallSpec -> String -> RpcResult Server String
    f spec blockTag = do
      mHeader <- resolveBlockHeader blockTag
      rpcId <- mkRpcId $ case spec of
            SpecCall txObj ->
              "eth_call_" ++ take 16 (BC.unpack $ B16.encode $ unHexData $ TxCall.data_ txObj)
            SpecCreate createObj ->
              "eth_create_" ++ take 16 (T.unpack $ createContractName createObj)
            SpecFuncCall fObj ->
              "eth_call_" ++ take 16 (T.unpack $ funcCallFunctionName fObj)
      liftIO $ putStrLn $ "eth_call: block=" ++ blockTag ++ " id=" ++ rpcId
      resp <- liftIO $ callVM $ JRCCallV2 spec mHeader rpcId
      case resp of
        Success _ result -> return $ "0x" ++ BC.unpack (B16.encode result)
        SuccessJson _ _ -> throwError $ rpcError (-32603) "unexpected JSON response from VM"
        Error _ msg -> do
          liftIO $ putStrLn $ "eth_call: vm-runner error: " ++ msg
          throwError $ rpcError 3 (T.pack $ "execution reverted: " ++ msg)

-- | Resolve a block tag ("latest"/"pending"/"earliest", a hex number, or a
-- block hash) to the header the VM should execute against. Nothing means the
-- VM's current best block.
resolveBlockHeader :: String -> RpcResult Server (Maybe BlockHeader)
resolveBlockHeader tag
  | tag `elem` ["latest", "pending", ""] = return Nothing
  | length stripped == 64 = fetch $ fetchBlockByHash tag
  | otherwise = fetch $ fetchBlockByNumber tag
  where
    stripped = if take 2 tag == "0x" then drop 2 tag else tag
    fetch io =
      liftIO io >>= \case
        Just blk -> return $ Just $ blockBlockData $ bPrimeToB blk
        Nothing -> throwError $ rpcError (-32602) (T.pack $ "block not found: " ++ tag)

-- strato_simulateV1 (eth_simulateV1-shaped): blockStateCalls executed
-- sequentially in one VM sandbox, so later calls see earlier calls' state;
-- everything is discarded afterwards. stateOverrides, blockOverrides,
-- validation and traceTransfers are rejected during parameter parsing.
newtype SimBlockCalls = SimBlockCalls { sbcCalls :: [CallSpec] }

instance FromJSON SimBlockCalls where
  parseJSON = withObject "blockStateCalls entry" $ \o -> do
    mSO <- o .:? "stateOverrides"
    mBO <- o .:? "blockOverrides"
    case (mSO :: Maybe Value, mBO :: Maybe Value) of
      (Just _, _) -> fail "strato_simulateV1: stateOverrides is not supported"
      (_, Just _) -> fail "strato_simulateV1: blockOverrides is not supported"
      _ -> SimBlockCalls <$> o .:? "calls" .!= []

newtype SimPayload = SimPayload [SimBlockCalls]

instance FromJSON SimPayload where
  parseJSON = withObject "strato_simulateV1 payload" $ \o -> do
    validation <- o .:? "validation" .!= False
    traceTransfers <- o .:? "traceTransfers" .!= False
    when validation $ fail "strato_simulateV1: validation is not supported"
    when traceTransfers $ fail "strato_simulateV1: traceTransfers is not supported"
    SimPayload <$> o .: "blockStateCalls"

strato_simulateV1 :: Method Server
strato_simulateV1 = toMethod "strato_simulateV1" f (Required "payload" :+: Optional "blockTag" "latest" :+: ())
  where
    f :: SimPayload -> String -> RpcResult Server Value
    f (SimPayload blocks) blockTag = do
      when (length blocks > 16) . throwError $
        rpcError (-32602) "strato_simulateV1: too many blockStateCalls entries (max 16)"
      when (sum (map (length . sbcCalls) blocks) > 64) . throwError $
        rpcError (-32602) "strato_simulateV1: too many calls (max 64)"
      mBlk <- liftIO $ fetchBlockByNumber blockTag
      blk' <- case mBlk of
        Just b -> return b
        Nothing -> throwError $ rpcError (-32602) (T.pack $ "block not found: " ++ blockTag)
      let header = blockBlockData $ bPrimeToB blk'
          baseNum = getBlockNumber blk'
          baseTime = floor . utcTimeToPOSIXSeconds $ getBlockTimestamp blk' :: Integer
          hexIt n = "0x" ++ showHex n ""
      rpcId <- mkRpcId "strato_simulateV1"
      resp <- liftIO $ callVM' debugCallTimeout $ JRCSimulate (map sbcCalls blocks) (Just header) rpcId
      v <- decodeTraceResponse resp
      case Ae.fromJSON v :: Ae.Result [[Value]] of
        Ae.Error e -> throwError $ rpcError (-32603) (T.pack $ "bad simulate payload: " ++ e)
        Ae.Success callResults ->
          return $ toJSON
            [ Ae.object
                [ "number" .= hexIt (baseNum + toInteger i),
                  "timestamp" .= hexIt (baseTime + toInteger i),
                  "calls" .= calls
                ]
            | (i, calls) <- zip [1 :: Int ..] callResults
            ]

getBlockTimestamp :: Block' -> UTCTime
getBlockTimestamp = timestamp . blockBlockData . bPrimeToB

strato_traceCall :: Method Server
strato_traceCall = toMethod "strato_traceCall" f (Required "txObject" :+: Optional "blockTag" "latest" :+: Optional "traceConfig" (TraceOptions False) :+: ())
  where
    f :: CallSpec -> String -> TraceOptions -> RpcResult Server Value
    f spec blockTag opts = do
      mHeader <- resolveBlockHeader blockTag
      rpcId <- mkRpcId $ case spec of
            SpecCall txObj ->
              "strato_traceCall_" ++ take 16 (BC.unpack $ B16.encode $ unHexData $ TxCall.data_ txObj)
            SpecCreate createObj ->
              "strato_traceCreate_" ++ take 16 (T.unpack $ createContractName createObj)
            SpecFuncCall fObj ->
              "strato_traceCall_" ++ take 16 (T.unpack $ funcCallFunctionName fObj)
      resp <- liftIO $ callVM' debugCallTimeout $ JRCTraceCall spec mHeader opts rpcId
      decodeTraceResponse resp

-- | Unwrap a SuccessJson payload from the VM into the JSON-RPC result.
decodeTraceResponse :: JsonRpcResponse -> RpcResult Server Value
decodeTraceResponse = \case
  SuccessJson _ bytes -> case decodeStrict bytes of
    Just v -> return v
    Nothing -> throwError $ rpcError (-32603) "invalid trace payload from VM"
  Error _ msg -> throwError $ rpcError (-32000) (T.pack msg)
  Success _ _ -> throwError $ rpcError (-32603) "unexpected binary response from VM"

-- | Ship a block's header and transactions to the VM for sandboxed replay,
-- tracing the target transaction (or every transaction when Nothing).
traceBlockVia :: String -> Block -> Maybe Keccak256 -> TraceOptions -> RpcResult Server Value
traceBlockVia idPrefix blk mTarget opts = do
  let header = blockBlockData blk
      txs = blockReceiptTransactions blk
  rpcId <- mkRpcId idPrefix
  resp <- liftIO $ callVM' debugCallTimeout $ JRCTraceBlockTxs header txs mTarget opts rpcId
  decodeTraceResponse resp

strato_traceTransaction :: Method Server
strato_traceTransaction = toMethod "strato_traceTransaction" f (Required "txHash" :+: Optional "traceConfig" (TraceOptions False) :+: ())
  where
    f :: EthHex Keccak256 -> TraceOptions -> RpcResult Server Value
    f (EthHex txHash) opts = do
      response <- liftIO $ runLocal $ TxResults.getTransactionResultClient txHash
      case response of
        Right (tr : _) -> do
          mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex (transactionResultBlockHash tr))
          case mBlk of
            Just blk ->
              traceBlockVia
                ("strato_traceTransaction_" ++ take 16 (keccak256ToHex txHash))
                (bPrimeToB blk)
                (Just txHash)
                opts
            Nothing -> throwError $ rpcError (-32602) "block not found for transaction"
        Right [] -> throwError $ rpcError (-32602) "transaction not found"
        Left err -> throwError $ rpcError (-32603) (formatClientError err)

strato_traceBlockByHash :: Method Server
strato_traceBlockByHash = toMethod "strato_traceBlockByHash" f (Required "blockHash" :+: Optional "traceConfig" (TraceOptions False) :+: ())
  where
    f :: EthHex Keccak256 -> TraceOptions -> RpcResult Server Value
    f (EthHex blockHash) opts = do
      let bh = keccak256ToHex blockHash
      mBlk <- liftIO $ fetchBlockByHash bh
      case mBlk of
        Just blk -> traceBlockVia ("strato_traceBlockByHash_" ++ take 24 bh) (bPrimeToB blk) Nothing opts
        Nothing -> throwError $ rpcError (-32602) (T.pack $ "block not found: " ++ bh)

strato_traceBlockByNumber :: Method Server
strato_traceBlockByNumber = toMethod "strato_traceBlockByNumber" f (Required "blockNumber" :+: Optional "traceConfig" (TraceOptions False) :+: ())
  where
    f :: String -> TraceOptions -> RpcResult Server Value
    f blockNumber opts = do
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      case mBlk of
        Just blk -> traceBlockVia ("strato_traceBlockByNumber_" ++ blockNumber) (bPrimeToB blk) Nothing opts
        Nothing -> throwError $ rpcError (-32602) (T.pack $ "block not found: " ++ blockNumber)

strato_traceBlock :: Method Server
strato_traceBlock = toMethod "strato_traceBlock" f (Required "rlpBlock" :+: Optional "traceConfig" (TraceOptions False) :+: ())
  where
    f :: String -> TraceOptions -> RpcResult Server Value
    f rlpHex opts = do
      let hexStr = if take 2 rlpHex == "0x" then drop 2 rlpHex else rlpHex
      case B16.decode (BC.pack hexStr) of
        Left e -> throwError $ rpcError (-32602) (T.pack $ "invalid hex: " ++ e)
        Right bytes -> do
          -- rlpDeserialize/rlpDecode are partial; force the decode here so a
          -- malformed block surfaces as an RPC error instead of a crash.
          eBlk <- liftIO . try @SomeException . evaluate $
            let blk = rlpDecode (rlpDeserialize bytes) :: Block
             in length (show blk) `seq` blk
          case eBlk of
            Left err -> throwError $ rpcError (-32602) (T.pack $ "invalid RLP block: " ++ show err)
            Right blk -> traceBlockVia "strato_traceBlock_rlp" blk Nothing opts

-------------------

-- Helpers for hex conversion of block numbers in params
parseBlockNum :: String -> Maybe Integer
parseBlockNum "latest" = Nothing
parseBlockNum "earliest" = Just 0
parseBlockNum "pending" = Nothing
parseBlockNum ('0':'x':hex) = case reads ("0x" ++ hex) :: [(Integer, String)] of
  [(n, _)] -> Just n
  _ -> Nothing
parseBlockNum s = case reads s :: [(Integer, String)] of
  [(n, _)] -> Just n
  _ -> Nothing

-- Fetch a block from the REST API and return the raw JSON
fetchBlockByNumber :: String -> IO (Maybe Block')
fetchBlockByNumber blockParam = do
  response <- case parseBlockNum blockParam of
    Nothing -> runLocal $ BlkLast.getBlkLastClient 1
    Just n ->
      runLocal $
        Blocks.getBlocksFilter Blocks.blocksFilterParams {Blocks.qbNumber = Just (fromIntegral n)}
  return $ case response of
    Right (blk : _) -> Just blk
    _ -> Nothing

fetchBlockByHash :: String -> IO (Maybe Block')
fetchBlockByHash hashStr = do
  let h = if take 2 hashStr == "0x" then drop 2 hashStr else hashStr
  response <- runLocal $
    Blocks.getBlocksFilter Blocks.blocksFilterParams {Blocks.qbHash = Just (keccak256FromHex h)}
  return $ case response of
    Right (blk : _) -> Just blk
    _ -> Nothing

eth_getBlockTransactionCountByHash :: Method Server
eth_getBlockTransactionCountByHash = toMethod "eth_getBlockTransactionCountByHash" f (Required "blockHash" :+: ())
  where
    f :: EthHex Keccak256 -> RpcResult Server String
    f (EthHex blockHash) = do
      mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex blockHash)
      case mBlk of
        Just blk -> return $ "0x" ++ showHex (length $ blockReceiptTransactions $ bPrimeToB blk) ""
        _ -> return "0x0"

eth_getBlockTransactionCountByNumber :: Method Server
eth_getBlockTransactionCountByNumber = toMethod "eth_getBlockTransactionCountByNumber" f (Required "blockNumber" :+: ())
  where
    f :: String -> RpcResult Server String
    f blockNumber = do
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      case mBlk of
        Just blk -> return $ "0x" ++ showHex (length $ blockReceiptTransactions $ bPrimeToB blk) ""
        _ -> return "0x0"

eth_getUncleCountByBlockHash :: Method Server
eth_getUncleCountByBlockHash = toMethod "eth_getUncleCountByBlockHash" f ()
  where
    f :: RpcResult Server String
    f = return "0x0"

eth_getUncleCountByBlockNumber :: Method Server
eth_getUncleCountByBlockNumber = toMethod "eth_getUncleCountByBlockNumber" f ()
  where
    f :: RpcResult Server String
    f = return "0x0"

eth_sign :: Method Server
eth_sign = toMethod "eth_sign" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_sign not supported"

eth_sendTransaction :: Method Server
eth_sendTransaction = toMethod "eth_sendTransaction" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_sendTransaction not supported, use eth_sendRawTransaction"

eth_sendRawTransaction :: Method Server
eth_sendRawTransaction = toMethod "eth_sendRawTransaction" f (Required "data" :+: ())
  where
    f :: HexData -> RpcResult Server Keccak256
    f (HexData rawTxBytes) = do
      liftIO $ putStrLn $ "eth_sendRawTransaction received " ++ show (B.length rawTxBytes) ++ " bytes"
      -- An EIP-2718 typed envelope (type byte, then payload) is not itself
      -- an RLP item; the decoder takes it as the string it travels as.
      let envelope = case B.uncons rawTxBytes of
            Just (typeByte, _) | typeByte > 0 && typeByte < 0x80 -> RLPString rawTxBytes
            _ -> rlpDeserialize rawTxBytes
          ethTx = rlpDecode envelope :: Transaction
          rawTx = txAndTime2RawTX API ethTx (-1) (UTCTime (fromGregorian 2000 1 1) 0)
          tx = RawTransaction' rawTx
          h = transactionHash ethTx
      liftIO $ putStrLn $ "eth_sendRawTransaction decoded tx hash: " ++ format h
      result <- liftIO $ runLocal $ Tx.postTxClient tx
      case result of
        Right h' -> do
          liftIO $ putStrLn $ "eth_sendRawTransaction strato hash: " ++ format h' ++ " returning eth hash: " ++ format h
          return h
        Left err -> throwError $ rpcError (-32603) (formatClientError err)

eth_estimateGas :: Method Server
eth_estimateGas = toMethod "eth_estimateGas" f (Required "txObject" :+: ())
  where
    f :: TxCallObject -> RpcResult Server String
    f _ = return $ "0x" ++ showHex walletGasEstimate ""

eth_getBlockByHash :: Method Server
eth_getBlockByHash = toMethod "eth_getBlockByHash" f (Required "blockHash" :+: Required "fullTransactions" :+: ())
  where
    f :: EthHex Keccak256 -> Bool -> RpcResult Server (Maybe EthBlock)
    f (EthHex blockHash) fullTxs = do
      mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex blockHash)
      traverse (toEthBlock fullTxs) mBlk

eth_getBlockByNumber :: Method Server
eth_getBlockByNumber = toMethod "eth_getBlockByNumber" f (Required "blockNumber" :+: Required "fullTransactions" :+: ())
  where
    f :: String -> Bool -> RpcResult Server (Maybe EthBlock)
    f blockNumber fullTxs = do
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      traverse (toEthBlock fullTxs) mBlk

-- | Select the Ethereum block representation based on the @fullTransactions@ flag.
toEthBlock :: Bool -> Block' -> RpcResult Server EthBlock
toEthBlock fullTxs blk = do
  baseFee <- blockBaseFee blk
  return $ (if fullTxs then EthBlockWithFullTxs else EthBlockWithTxHashes) (blockBloom blk) baseFee (bPrimeToB blk)

-- | Resolve a block's @logsBloom@ for the Ethereum RPC shape. STRATO
-- historically stored a dummy bloom in block headers; serve the stored value
-- only when it is a real 256-byte non-empty bloom (as written by the block
-- producer going forward), otherwise a null bloom. Receipts (not blocks) carry
-- the compute-at-read bloom for historical blocks, so this stays a cheap pure
-- check and does not add a Cirrus round-trip to every block lookup.
blockBloom :: Block' -> B.ByteString
blockBloom blk =
  let stored = Class.blockHeaderLogsBloom (blockBlockData (bPrimeToB blk))
  in if B.length stored == 256 && B.any (/= 0) stored then stored else emptyLogsBloom

-- | Reconstruct a transaction's logs from the Cirrus @event@ table, skipping any
-- event that cannot be resolved (missing code / event def) so one bad event does
-- not fail the whole receipt.
-- | The transaction's events as Ethereum logs, and what its payer was charged
-- in the native currency: the STRATO a FeePaid event reports burning, nothing
-- when it reports a voucher, and the legacy flat fee where the fee
-- implementation emits no FeePaid at all. FeePaid is emitted inside the fee
-- DELEGATECALL, so it is attributed to the payer and matched by name only.
txLogsAndFee :: Keccak256 -> RpcResult Server ([EthLog], Integer)
txLogsAndFee txHash = do
  rows <- runCodeDBM $ queryEventsByTxHash (T.pack (keccak256ToHex txHash)) (maxLogResults + 1)
  ethLogs <- catMaybes <$> runCodeDBM (mapM eventRowToLogMaybe rows)
  return (ethLogs, feeCharged rows)
  where
    feeCharged rows = case find ((== "FeePaid") . erEventName) rows of
      Nothing -> legacyFee
      Just row -> case (attr "method" row, attr "amount" row >>= readInteger) of
        (Just "FeeMethod.VOUCHER", _) -> 0
        (_, Just amount) -> amount
        _ -> legacyFee
    attr name row = case M.lookup name (erAttributes row) of
      Just (String s) -> Just s
      _ -> Nothing
    readInteger s = case reads (T.unpack s) of
      [(n, "")] -> Just n
      _ -> Nothing

-- | Hex-encoded (@0x@-prefixed) Ethereum logs bloom for a set of logs.
logsBloomHex :: [EthLog] -> String
logsBloomHex ls = "0x" ++ BC.unpack (B16.encode (ethLogsBloom ls))

-- | The bare STRATO transaction carries no block context, so the Ethereum
-- @blockHash@/@blockNumber@/@transactionIndex@ fields are resolved the same way
-- the receipt path does: look up the transaction result for its block hash,
-- fetch that block, and locate the transaction's index within it.
eth_getTransactionByHash :: Method Server
eth_getTransactionByHash = toMethod "eth_getTransactionByHash" f (Required "txHash" :+: ())
  where
    f :: EthHex Keccak256 -> RpcResult Server (Maybe Value)
    f (EthHex txHash) = do
      response <- liftIO $ runLocal $ TxResults.getTransactionResultClient txHash
      case response of
        Right (tr : _) -> do
          let blkHash = transactionResultBlockHash tr
          mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex blkHash)
          let blkNum = maybe 0 getBlockNumber mBlk
              txs    = maybe [] (blockReceiptTransactions . bPrimeToB) mBlk
          return $ case findIndex (\t -> transactionHash t == transactionResultTransactionHash tr) txs of
            Just idx -> Just $ txToEthValue blkHash blkNum (fromIntegral idx) (txs !! idx)
            Nothing  -> Nothing
        Right [] -> return Nothing
        Left err -> throwError $ rpcError (-32603) (formatClientError err)

eth_getTransactionByBlockHashAndIndex :: Method Server
eth_getTransactionByBlockHashAndIndex = toMethod "eth_getTransactionByBlockHashAndIndex" f (Required "blockHash" :+: Required "index" :+: ())
  where
    f :: EthHex Keccak256 -> String -> RpcResult Server (Maybe Transaction')
    f (EthHex blockHash) indexStr = do
      let idx = case parseBlockNum indexStr of
            Just n -> fromIntegral n
            Nothing -> 0 :: Int
      mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex blockHash)
      return $ case mBlk of
        Just blk ->
          let txs = blockReceiptTransactions $ bPrimeToB blk
           in if idx < length txs
                then Just $ Transaction' (txs !! idx)
                else Nothing
        _ -> Nothing

eth_getTransactionByBlockNumberAndIndex :: Method Server
eth_getTransactionByBlockNumberAndIndex = toMethod "eth_getTransactionByBlockNumberAndIndex" f (Required "blockNumber" :+: Required "index" :+: ())
  where
    f :: String -> String -> RpcResult Server (Maybe Transaction')
    f blockNumber indexStr = do
      let idx = case parseBlockNum indexStr of
            Just n -> fromIntegral n
            Nothing -> 0 :: Int
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      return $ case mBlk of
        Just blk ->
          let txs = blockReceiptTransactions $ bPrimeToB blk
           in if idx < length txs
                then Just $ Transaction' (txs !! idx)
                else Nothing
        _ -> Nothing

eth_getTransactionReceipt :: Method Server
eth_getTransactionReceipt = toMethod "eth_getTransactionReceipt" f (Required "txHash" :+: ())
  where
    f :: EthHex Keccak256 -> RpcResult Server (Maybe TransactionReceipt)
    f (EthHex txHash) = do
      response <- liftIO $ runLocal $ TxResults.getTransactionResultClient txHash
      case response of
        Right (tr : _) -> Just <$> buildReceipt tr
        Right [] -> return Nothing
        Left err -> throwError $ rpcError (-32603) (formatClientError err)

    buildReceipt :: TransactionResult -> RpcResult Server TransactionReceipt
    buildReceipt tr = do
      mBlk <- liftIO $ fetchBlockByHash (keccak256ToHex (transactionResultBlockHash tr))
      let blkNum = maybe 0 getBlockNumber mBlk
          txs = maybe [] (blockReceiptTransactions . bPrimeToB) mBlk
      case find (\t -> transactionHash t == transactionResultTransactionHash tr) txs of
        Just tx -> do
          (ethLogs, fee) <- txLogsAndFee (transactionResultTransactionHash tr)
          return $ mkTransactionReceipt tr tx blkNum fee (map toJSON ethLogs) (logsBloomHex ethLogs)
        Nothing -> throwError $ rpcError (-32603) "Transaction not found in block"

-- | All transaction receipts for a block. The block parameter is a 32-byte
-- block hash, a hex block number, or a tag (@latest@/@earliest@/@pending@);
-- returns @null@ when the block is unknown.
eth_getBlockReceipts :: Method Server
eth_getBlockReceipts = toMethod "eth_getBlockReceipts" f (Required "block" :+: ())
  where
    f :: String -> RpcResult Server (Maybe [TransactionReceipt])
    f blockParam = do
      mBlk <- liftIO $ fetchBlockForReceipts blockParam
      case mBlk of
        Nothing  -> return Nothing
        Just blk -> do
          let blkNum = getBlockNumber blk
              txs    = blockReceiptTransactions $ bPrimeToB blk
          Just <$> zipWithM (buildBlockReceipt blkNum) [0 ..] txs

    -- Disambiguate a 32-byte block hash (64 hex chars) from a number/tag.
    fetchBlockForReceipts :: String -> IO (Maybe Block')
    fetchBlockForReceipts param
      | length (dropHexPrefix param) == 64 = fetchBlockByHash param
      | otherwise                          = fetchBlockByNumber param

    dropHexPrefix ('0':'x':xs) = xs
    dropHexPrefix ('0':'X':xs) = xs
    dropHexPrefix xs           = xs

    buildBlockReceipt :: Integer -> Integer -> Transaction -> RpcResult Server TransactionReceipt
    buildBlockReceipt blkNum idx tx = do
      response <- liftIO $ runLocal $ TxResults.getTransactionResultClient (transactionHash tx)
      case response of
        Right (tr : _) -> do
          (ethLogs, fee) <- txLogsAndFee (transactionHash tx)
          return $ (mkTransactionReceipt tr tx blkNum fee (map toJSON ethLogs) (logsBloomHex ethLogs)) { transactionIndex = EthHex idx }
        Right []       -> throwError $ rpcError (-32603) "receipt not found for transaction in block"
        Left err       -> throwError $ rpcError (-32603) (formatClientError err)

-- | @callTracer@-style trace of every transaction in a block. STRATO runs
-- SolidVM (no EVM opcodes), so the geth @structLogs@ tracer is impossible; we
-- return the same @callTracer@ frame regardless of the requested tracer. Each
-- entry carries the transaction @input@ (calldata, including any ERC-8021
-- suffix); @calls@ is empty (internal calls are not instrumented). The tracer
-- options argument is accepted and ignored. Returns @null@ for unknown blocks.
debug_traceBlockByHash :: Method Server
debug_traceBlockByHash = toMethod "debug_traceBlockByHash" f (Required "blockHash" :+: Optional "options" Null :+: ())
  where
    f :: String -> Value -> RpcResult Server (Maybe [BlockTrace])
    f blockHash _options = do
      mBlk <- liftIO $ fetchBlockByHash blockHash
      case mBlk of
        Nothing  -> return Nothing
        Just blk -> Just <$> mapM buildTrace (blockReceiptTransactions $ bPrimeToB blk)

    buildTrace :: Transaction -> RpcResult Server BlockTrace
    buildTrace tx = do
      response <- liftIO $ runLocal $ TxResults.getTransactionResultClient (transactionHash tx)
      case response of
        Right (tr : _) -> return $ BlockTrace (transactionHash tx) (mkCallFrame tr tx)
        Right []       -> throwError $ rpcError (-32603) "trace not found for transaction in block"
        Left err       -> throwError $ rpcError (-32603) (formatClientError err)

eth_getUncleByBlockHashAndIndex :: Method Server
eth_getUncleByBlockHashAndIndex = toMethod "eth_getUncleByBlockHashAndIndex" f ()
  where
    f :: RpcResult Server (Maybe Block')
    f = return Nothing

eth_getUncleByBlockNumberAndIndex :: Method Server
eth_getUncleByBlockNumberAndIndex = toMethod "eth_getUncleByBlockNumberAndIndex" f ()
  where
    f :: RpcResult Server (Maybe Block')
    f = return Nothing

eth_getCompilers :: Method Server
eth_getCompilers = toMethod "eth_getCompilers" f ()
  where
    f :: RpcResult Server String
    f = return "[]"

eth_compileLLL :: Method Server
eth_compileLLL = toMethod "eth_compileLLL" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_compileLLL not supported"

eth_compileSolidity :: Method Server
eth_compileSolidity = toMethod "eth_compileSolidity" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_compileSolidity not supported"

eth_compileSerpent :: Method Server
eth_compileSerpent = toMethod "eth_compileSerpent" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_compileSerpent not supported"

eth_newFilter :: Method Server
eth_newFilter = toMethod "eth_newFilter" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_newFilter not yet implemented"

eth_newBlockFilter :: Method Server
eth_newBlockFilter = toMethod "eth_newBlockFilter" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_newBlockFilter not yet implemented"

eth_newPendingTransactionFilter :: Method Server
eth_newPendingTransactionFilter = toMethod "eth_newPendingTransactionFilter" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_newPendingTransactionFilter not yet implemented"

eth_uninstallFilter :: Method Server
eth_uninstallFilter = toMethod "eth_uninstallFilter" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_uninstallFilter not yet implemented"

eth_getFilterChanges :: Method Server
eth_getFilterChanges = toMethod "eth_getFilterChanges" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_getFilterChanges not yet implemented"

eth_getFilterLogs :: Method Server
eth_getFilterLogs = toMethod "eth_getFilterLogs" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_getFilterLogs not yet implemented"

data LogFilter = LogFilter
  { lfFromBlock :: Maybe String
  , lfToBlock   :: Maybe String
  , lfBlockHash :: Maybe String
  , lfAddress   :: Maybe [String]
  , lfTopics    :: [Maybe [String]]
  } deriving (Show, Generic)

maxLogBlockRange :: Integer
maxLogBlockRange = 10000

maxLogResults :: Int
maxLogResults = 1000

parseLogBlockNum :: Integer -> String -> Maybe Integer
parseLogBlockNum latest "latest" = Just latest
parseLogBlockNum latest "pending" = Just latest
parseLogBlockNum _ block = parseBlockNum block

topic0EventName :: [Maybe [String]] -> Maybe T.Text
topic0EventName (Just [topic0] : _)
  | null normalized = Nothing
  | otherwise = T.pack <$> lookup normalized standardEventTopics
  where
    normalized = map toLower $ strip0x topic0
    strip0x ('0':'x':xs) = xs
    strip0x ('0':'X':xs) = xs
    strip0x xs = xs
topic0EventName _ = Nothing

standardEventTopics :: [(String, String)]
standardEventTopics =
  [ (eventSignatureTopic "Approval(address,address,uint256)", "Approval"),
    (eventSignatureTopic "Transfer(address,address,uint256)", "Transfer")
  ]

eventSignatureTopic :: String -> String
eventSignatureTopic = keccak256ToHex . hash . BC.pack

instance FromJSON LogFilter where
  parseJSON = withObject "LogFilter" $ \o -> do
    fromBlock <- o .:? "fromBlock"
    toBlock <- o .:? "toBlock"
    blockHash <- o .:? "blockHash"
    when (isJust blockHash && (isJust fromBlock || isJust toBlock)) $
      fail "blockHash cannot be combined with fromBlock or toBlock"
    mapM_ validateBlockHash blockHash
    addresses <- o .:? "address" >>= traverse parseAddresses
    filterTopics <- o .:? "topics" .!= [] >>= mapM parseTopic
    pure $ LogFilter fromBlock toBlock blockHash addresses filterTopics
    where
      parseAddresses (String addr) = pure [T.unpack addr]
      parseAddresses value = parseJSON value
      parseTopic Null = pure Nothing
      parseTopic (String topic) = pure $ Just [T.unpack topic]
      parseTopic value = Just <$> parseJSON value
      validateBlockHash value =
        case B16.decode (BC.pack $ drop 2 value) of
          Right bytes | take 2 value `elem` ["0x", "0X"] && B.length bytes == 32 -> pure ()
          _ -> fail "blockHash must be a 32-byte hex hash"

eth_getLogs :: Method Server
eth_getLogs = toMethod "eth_getLogs" f (Required "filter" :+: ())
  where
    f :: LogFilter -> RpcResult Server [Value]
    f filt = do
      let fromTag = fromMaybe "latest" $ lfFromBlock filt
          toTag = fromMaybe "latest" $ lfToBlock filt
          mAddr = fmap (map T.pack) (lfAddress filt)
          mHash = fmap (T.pack . map toLower) (lfBlockHash filt)
          mEventName = topic0EventName (lfTopics filt)
      latest <- if not (isJust mHash) && any (`elem` ["latest", "pending"]) [fromTag, toTag]
        then do
          response <- liftIO $ runLocal $ BlkLast.getBlkLastClient 1
          case response of
            Right (blk : _) -> pure $ getBlockNumber blk
            Right [] -> throwError $ rpcError (-32603) "empty block list from server"
            Left err -> throwError $ rpcError (-32603) $ formatClientError err
        else pure 0
      (fromBlock, toBlock) <- if isJust mHash
        then pure (0, 0)
        else case (parseLogBlockNum latest fromTag, parseLogBlockNum latest toTag) of
          (Just start, Just end) | start >= 0 && end >= start -> pure (start, end)
          _ -> throwError $ rpcError (-32602) "invalid log block range"
      when (toBlock >= fromBlock && toBlock - fromBlock > maxLogBlockRange) $
        throwError $ rpcError (-32602) $
          T.pack $
            "eth_getLogs block range exceeds " ++ show maxLogBlockRange ++ " blocks; use smaller ranges"
      rows <- runCodeDBM $ queryEvents mAddr mHash fromBlock toBlock mEventName (maxLogResults + 1)
      when (length rows > maxLogResults) $
        throwError $ rpcError (-32602) $
          T.pack $
            "eth_getLogs result exceeds " ++ show maxLogResults ++ " candidate events; use smaller ranges or narrower filters"
      -- Skip any event that cannot be resolved (missing code / event def)
      -- rather than failing the whole request, matching the receipt path.
      logs <- catMaybes <$> runCodeDBM (mapM eventRowToLogMaybe rows)
      let filtered = filter (matchesTopics (lfTopics filt)) logs
      return $ map toJSON filtered

eth_getWork :: Method Server
eth_getWork = toMethod "eth_getWork" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_getWork not supported"

eth_submitWork :: Method Server
eth_submitWork = toMethod "eth_submitWork" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_submitWork not supported"

eth_submitHashrate :: Method Server
eth_submitHashrate = toMethod "eth_submitHashrate" f ()
  where
    f :: RpcResult Server String
    f = throwError $ rpcError (-32601) "eth_submitHashrate not supported"

-- ============================================================================
-- STRATO bridge JSON-RPC endpoints (Phase 0 spec §9)
--
-- These two methods feed the proof-based bridge withdrawal flow on Ethereum:
--
--  * strato_getFinalizedHeader -- provides what the on-chain STRATOLightClient
--    needs to advance its tip: the canonical RLP-encoded header (with the
--    signatures field emptied so the bytes match what validators signed) and
--    the original commit signatures.
--
--  * strato_getReceiptProof -- intended to provide the per-transaction MPT
--    inclusion proof against header.receiptsRoot. The receipts trie is empty
--    until the receipts-root fork lands (PR 4); until then this returns the
--    header info but null receipt and empty proof.
-- ============================================================================

data FinalizedHeaderResponse = FinalizedHeaderResponse
  { fhrHeaderRLP :: String
  , fhrSignatures :: [String]
  }

instance ToJSON FinalizedHeaderResponse where
  toJSON FinalizedHeaderResponse{..} = object
    [ "headerRLP" .= fhrHeaderRLP
    , "signatures" .= fhrSignatures
    ]

data ReceiptProofResponse = ReceiptProofResponse
  { rprHeaderRLP :: String
  , rprSignatures :: [String]
  , rprReceiptRLP :: Maybe String
  , rprMptProof :: [String]
  }

instance ToJSON ReceiptProofResponse where
  toJSON ReceiptProofResponse{..} = object
    [ "headerRLP" .= rprHeaderRLP
    , "signatures" .= rprSignatures
    , "receiptRLP" .= rprReceiptRLP
    , "mptProof" .= rprMptProof
    ]

bytesToHex :: B.ByteString -> String
bytesToHex bs = "0x" ++ BC.unpack (B16.encode bs)

-- Decompose a fetched block into the canonical-header bytes and the
-- commit-signature list. Used by both bridge endpoints below.
headerBytesAndSigs :: BlockHeader -> (String, [String])
headerBytesAndSigs hdr =
  let sigs = getBlockSignatures hdr
      hdrSansSigs = clearBlockSignatures hdr
      headerBytes = rlpSerialize (rlpEncode hdrSansSigs)
   in (bytesToHex headerBytes, map (bytesToHex . exportSignature) sigs)

strato_getFinalizedHeader :: Method Server
strato_getFinalizedHeader =
  toMethod "strato_getFinalizedHeader" f (Required "blockNumber" :+: ())
  where
    f :: String -> RpcResult Server (Maybe FinalizedHeaderResponse)
    f blockNumber = do
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      return $ case mBlk of
        Just blk' ->
          let hdr = blockBlockData (bPrimeToB blk')
              (rlpHex, sigsHex) = headerBytesAndSigs hdr
           in Just $ FinalizedHeaderResponse rlpHex sigsHex
        Nothing -> Nothing

-- | The raw proofs behind 'eth_getProof', against an explicit state root. The
-- REST state-proof route resolves a block itself and calls this, so the header
-- it returns and the proofs always describe the same state.
strato_getStateProof :: Method Server
strato_getStateProof =
  toMethod "strato_getStateProof" f (Required "stateRoot" :+: Required "address" :+: Required "keys" :+: ())
  where
    f :: EthHex Keccak256 -> Address -> [HexData] -> RpcResult Server StateProof
    f (EthHex sr) = getStateProof (StateRoot $ keccak256ToByteString sr)

strato_getReceiptProof :: Method Server
strato_getReceiptProof =
  toMethod "strato_getReceiptProof" f (Required "blockNumber" :+: Required "txIndex" :+: ())
  where
    f :: String -> Int -> RpcResult Server (Maybe ReceiptProofResponse)
    f blockNumber txIndex = do
      mBlk <- liftIO $ fetchBlockByNumber blockNumber
      case mBlk of
        Nothing -> return Nothing
        Just blk' -> do
          let hdr = blockBlockData (bPrimeToB blk')
              (rlpHex, sigsHex) = headerBytesAndSigs hdr
          -- Delegate proof generation to the REST endpoint. The receipts trie
          -- is rebuilt server-side from the receipt_ref table; pre-fork
          -- blocks return an empty proof (because receipt_ref has nothing
          -- for them and the rebuilt trie is empty), which the on-chain
          -- verifier will reject -- as expected pre-fork.
          let blkHash = Class.blockHash (bPrimeToB blk')
          response <- liftIO $ runLocal $ Receipts.getReceiptProofByHashClient blkHash txIndex
          case response of
            Right pr ->
              return $ Just $
                ReceiptProofResponse
                  rlpHex
                  sigsHex
                  (Just (Receipts.rprReceiptRLP pr))
                  (Receipts.rprMptProof pr)
            Left _ ->
              -- Likely a 404 (no receipt at that index, or no block with
              -- that hash). Fall back to header-only response so callers can
              -- still drive the light client.
              return $ Just $ ReceiptProofResponse rlpHex sigsHex Nothing []
