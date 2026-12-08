{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeOperators #-}

module Executable.EthereumVM2
  ( handleVmTasks,
    writeBlockSummary,
    processBlocks,
  )
where

--import           Data.List.Split                       (chunksOf)

import BlockApps.Crossmon
import BlockApps.Logging
import qualified Blockchain.Bagger as Bagger
import qualified Blockchain.Bagger.BaggerState as B
import Blockchain.BlockChain
import Blockchain.Blockstanbul (PreprepareDecision(..))
import Blockchain.DB.BlockSummaryDB
import Blockchain.Data.Block
import Blockchain.Data.BlockHeader
import Blockchain.Data.BlockSummary
import Blockchain.Data.ProposalFacts
import qualified Control.Monad.Composable.StateDB as MP
import Blockchain.Event hiding (selfAddress)
import Blockchain.TraceReplay (runJsonRpcCommandTraced)
import Blockchain.Model.WrappedBlock
import Blockchain.Sequencer.Event
import Blockchain.Strato.Indexer.Model (IndexEvent (..))
import Blockchain.Strato.Model.Class
import qualified Blockchain.Strato.Model.Keccak256 as Keccak256
import Blockchain.Strato.Model.MicroTime
import Blockchain.VMContext
import Blockchain.VMOut
import Blockchain.VMOptions (flags_disableSqlIndexing)
import Blockchain.Wiring ()
import Blockchain.VMMetrics
import Blockchain.EthConf (ethConf, networkConfig, quarryConfig)
import qualified Blockchain.EthConf.Model as Conf
import Control.Arrow ((&&&))
import Control.Monad
import Control.Monad.IO.Class (MonadIO, liftIO)
import qualified Control.Monad.Change.Alter as A
import qualified Control.Monad.Change.Modify as Mod
import Data.Foldable hiding (fold)
import qualified Data.Map as M
import qualified Data.Set as S
import Data.Maybe
import qualified Data.Text as T
import Data.Traversable (for)
import qualified Text.Colors as CL
import Text.Format (format)
import Text.Printf
import Text.Tools

microtimeCutoff :: Microtime
microtimeCutoff = secondsToMicrotime (Conf.mempoolLivenessCutoff (quarryConfig ethConf))
{-# NOINLINE microtimeCutoff #-}

handleVmTasks :: VmInEventBatch -> ContextM [BlockVerificationFailure]
handleVmTasks InBatch {..} = do
  mpResps <- for mpNodesReqs $ \(o, srs) -> do
    nds <- catMaybes <$> traverse MP.lookupNode srs
    pure $! OutMPNodesResponse o nds
  mapM_ emitOut mpResps
  -- Trie nodes peers send (mpNodesResps) are not stored here. The one reader
  -- that asks for them, the state-root mismatch diagnosis (fetchMPNode), takes
  -- the node it asked for off the task topic, checks its hash and keeps it.
  -- Stored here, any peer could write nodes nobody asked for to disk for good.

  rpcResps <- do
    bbHash <- do
      bbi <- getContextBestBlockInfo
      case bbi of
        ContextBestBlockInfo h _ _ -> pure h
        Unspecified -> pure Keccak256.zeroHash
    resps <- withCurrentBlockHashNoCommit bbHash $ traverse runJsonRpcCommandTraced rpcCommands
    recordSeqEventCount bLen tLen
    pure resps
  mapM_ (emitOut . OutJSONRPC) rpcResps

  (txEvents, (numPoolable, deferred, admittedWork)) <- processTransactions txPairs
  mapM_ emitOut txEvents
  failures <- processBlocks blocks
  -- A sender with nothing to pay a fee with before this batch's blocks may be
  -- funded by one of them: its transactions are admitted now that they are in.
  -- One those blocks already mined is left out: the pool only knows the last
  -- block's transactions, so it would publish a false NonceTooLow for it.
  let applied = case failures of
        f : _ -> takeWhile ((/= _bvfBlockHash f) . outputBlockHash) blocks
        [] -> blocks
      mined = S.fromList [otHash t | b <- applied, t <- obReceiptTransactions b]
      retry = filter ((`S.notMember` mined) . otHash) deferred
  unless (null retry) . void $ Bagger.addTransactionsToMempool retry
  -- The other validators expect a proposal only for work a block can take, so
  -- they arm their dead-proposer timers on this, not on any new transaction. New
  -- blocks change the height and can leave work they made executable, so the
  -- pool is asked again after them; the sequencer ignores work for another height.
  hasWork <- if null blocks then pure admittedWork else Bagger.hasPendingWork
  when hasWork $ emitOut . OutPoolHasWork =<< Bagger.nextBlockNumber

  mPreDec <- do
    case preprepareBlock of
      Nothing -> pure Nothing
      Just block -> do
        let bHeader = blockBlockData block
            bHash = blockHeaderHash bHeader
            allTxs = blockReceiptTransactions block
            allWrapped = wrapIngestBlockTransaction bHash <$> allTxs
            otxs = catMaybes allWrapped
            droppedCount = length allTxs - length otxs
        when (droppedCount > 0) $
          $logWarnS "preprepare" . T.pack $
            "Rejecting preprepare block #" ++ show (number bHeader) ++ " (" ++ format bHash ++ "): "
            ++ show droppedCount ++ " of " ++ show (length allTxs)
            ++ " tx(s) have unrecoverable signatures"
        mSumm <- A.lookup (A.Proxy @BlockSummary) (parentHash bHeader)
        case (mSumm, recoverProposer bHeader) of
          -- The sequencer turns a committed block into one it can emit only if
          -- every signer is recoverable, and drops the whole block otherwise
          -- (ingestBlockToSequencedBlock). Accepting such a proposal after
          -- running the rest of it would let one proposer halt the chain at
          -- the commit, so the proposal is refused before it can get there.
          _ | droppedCount > 0 -> pure $ Just RejectPreprepare
          (Nothing, _) -> pure Nothing
          (_, Left err) -> do
            $logWarnS "preprepare" . T.pack $
              "Rejecting preprepare block #" ++ show (number bHeader) ++ " (" ++ format bHash ++ "): " ++ err
            pure $ Just RejectPreprepare
          (Just summ, Right proposer) -> do
            let bHeader' = case bHeader of
                            -- imitate parent block as closely as possible (most important is the stateroot)
                            -- NOTE: Do NOT override `number` - transactions must see the actual block number
                            -- they're in, otherwise contracts that store block.number will produce different
                            -- state roots during validation vs creation.
                            BlockHeader {} -> bHeader {
                              parentHash = bSumParentHash summ,
                              stateRoot = bSumStateRoot summ,
                              gasLimit = bSumGasLimit summ
                            }
                            BlockHeaderV2 {} -> bHeader {
                              parentHash = bSumParentHash summ,
                              stateRoot = bSumStateRoot summ
                            }
                            -- NOTE: Do NOT override `parentHash` either - block.prevProposer /
                            -- block.prevIntendedProposer resolve the *parent's* BlockSummary
                            -- through this field. Pointing it at the grandparent makes any
                            -- transaction that reads them produce a different state root here
                            -- than the proposer and the authoritative replay computed, so the
                            -- proposal is rejected and the round changes forever.
                            BlockHeaderV3 {} -> bHeader {
                              stateRoot = bSumStateRoot summ
                            }
            -- Verification always replays the whole block in one run, so it
            -- always has the block's first transaction to attach the rewards
            -- to; any leftover means the block has no transactions at all, and
            -- then the miner drops them too. Nothing to carry here.
            (_, res) <- Bagger.runFromStateRoot
              --account
              mineTransactions
              (bSumGasLimit summ)
              bHeader'
              otxs
              proposer
              -- Replays the whole block from the parent state root, so this run
              -- is the one that pays its rewards.
              True
            case res of
              Right (sr, trrs, _) -> do
                $logDebugS "handleVmEvents/preprepareBlock" . T.pack $ "Stateroot we got: " <> format sr
                $logDebugS "handleVmEvents/preprepareBlock" . T.pack $ "Stateroot in block: " <> format (stateRoot bHeader)
                blockFailures <- verifyBlock block (trrs, Just sr) summ
                case blockFailures of
                  [] -> pure . Just $ AcceptPreprepare bHash
                  _  -> do
                    $logDebugS "handleVmEvents/preprepareBlock" . T.pack $ show blockFailures
                    pure $ Just RejectPreprepare
              _ -> pure $ Just RejectPreprepare
  $logDebugS "handleVmEvents/mPreDec" . T.pack $ format mPreDec
  traverse_ (emitOut . OutPreprepareResponse) mPreDec

  mSelfAddress <- _selfAddress <$> Mod.get (Mod.Proxy @ContextState)
  proposing <- _isProposer <$> Mod.get (Mod.Proxy @ContextState)
  mNewBlock <- do
    -- todo: perhaps we shouldnt even add TXs to the mempool, it might make for a VERY large checkpoint
    -- todo: which may fail
    bState <- Bagger.getBaggerState
    let pending = B.pending bState
        hasTxs = (numPoolable > 0) || not (M.null pending)
        shouldOutputBlocks = hasTxs && proposing
    $logInfoS "evm/loop/newBlock" . T.pack $
      printf
        "Num poolable: %d, num pending: %d"
        numPoolable
        (M.size pending)
    multilineLog "evm/loop/newBlock" $
      boringBox
        [ CL.yellow "Decision making for block creation:",
          "hasTxs: " ++ formatBool hasTxs,
          "isProposer: " ++ formatBool proposing,
          "shouldOutputBlocks: " ++ formatBool shouldOutputBlocks
        ]
    $logDebugS "evm/loop/newBlock" $ T.pack $ "Queued: " ++ show numPoolable
    $logDebugS "evm/loop/newBlock" $ T.pack $ "Pending: " ++ show (length pending)
    $logInfoS "evm/loop/newBlock" "about to evaluate shouldOutputBlocks"
    if shouldOutputBlocks
      then do
        $logInfoS "evm/loop/newBlock" "calling Bagger.makeNewBlock"
        newBlock <- Bagger.makeNewBlock mineTransactions mSelfAddress
        if not . null $ obReceiptTransactions newBlock
          then pure $ Just newBlock
          else pure Nothing
      else pure Nothing

  for_ mNewBlock $ emitOut . OutBlock
  pure failures

processBlocks :: [OutputBlock] -> ContextM [BlockVerificationFailure]
processBlocks blocks = do
  $logInfoS "evm/processBlocks" $ T.pack $ "Running " ++ show (length blocks) ++ " blocks"
  processBlockSummaries blocks
  addBlocks blocks

processBlockSummaries ::
  ( MonadIO m,
    MonadLogger m,
    HasBlockSummaryDB m
  ) =>
  [OutputBlock] ->
  m ()
processBlockSummaries = mapM_ $ \b -> do
  let number' = number $ obBlockData b
      txCount = length $ obReceiptTransactions b
  recordMaxBlockNumber "vm_seqevents" number'
  $logDebugS "evm/processBlockSummaries" . T.pack $
    concat
      [ "Received block number ",
        show number',
        " with ",
        show txCount,
        " transactions from seqEvents"
      ]
  writeBlockSummary b

processTransactions ::
  [(Timestamp, OutputTx)] ->
  ContextM ([VmOutEvent], (Int, [OutputTx], Bool))
processTransactions = uncurry (fmap . (,)) . (outputTransactions &&& getNumPoolable)

-- | Admit the new transactions that are still live: how many there were, those
-- held back until this batch's blocks are in (their senders hold nothing to pay
-- a fee with yet), and whether the admitted ones gave the next block work.
getNumPoolable ::
  [(Timestamp, OutputTx)] ->
  ContextM (Int, [OutputTx], Bool)
getNumPoolable txPairs = do
  $logDebugS "evm/getNumPoolable" $ T.pack $ "allTxs :: " ++ show txPairs
  let allNewTxs = txPairs -- PrivateHashTXs have chainId = Nothing
  !currentMicrotime <- liftIO getCurrentMicrotime
  $logInfoS "evm/getNumPoolable" $ T.pack $ "currentMicrotime :: " ++ show currentMicrotime

  forM_ allNewTxs $ \(ts, _) ->
    $logInfoS "evm/getNumPoolable/allNewTxs" $ T.pack $ "math :: " ++ show currentMicrotime ++ " - " ++ show ts ++ " = " ++ show (currentMicrotime - ts) ++ "; <= " ++ show microtimeCutoff ++ "? " ++ show ((currentMicrotime - ts) <= microtimeCutoff)
  let !poolableNewTxs = [t | (ts, t) <- allNewTxs, abs (currentMicrotime - ts) <= microtimeCutoff]
  $logInfoS "evm/loop" (T.pack ("adding " ++ show (length poolableNewTxs) ++ "/" ++ show (length allNewTxs) ++ " txs to mempool"))
  (ready, deferred) <- Bagger.splitHoldingNothing poolableNewTxs
  hasWork <- if null ready then pure False else Bagger.addTransactionsToMempool ready
  return (length poolableNewTxs, deferred, hasWork)

outputTransactions :: [(Timestamp, OutputTx)] -> [VmOutEvent]
outputTransactions
  | flags_disableSqlIndexing = const []
  | otherwise = map $ OutIndexEvent . uncurry IndexTransaction

writeBlockSummary :: HasBlockSummaryDB m => OutputBlock -> m ()
writeBlockSummary block = do
  let sha = outputBlockHash block
      header = obBlockData block
      txCnt = fromIntegral $ length (obReceiptTransactions block)
  -- the parent's facts carry the round this height started at (none for genesis / legacy parents)
  parentFacts <- maybe noProposalFacts bSumProposalFacts <$> A.lookup (A.Proxy @BlockSummary) (parentHash header)
  putBSum sha (blockHeaderToBSum (Conf.networkID (networkConfig ethConf)) parentFacts header txCnt)

