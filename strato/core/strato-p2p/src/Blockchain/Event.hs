{-# LANGUAGE BangPatterns        #-}
{-# LANGUAGE ConstraintKinds     #-}
{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE FlexibleContexts    #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE MonoLocalBinds      #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE PolyKinds           #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell     #-}
{-# LANGUAGE TupleSections       #-}
{-# LANGUAGE TypeApplications    #-}
{-# LANGUAGE TypeFamilies        #-}
{-# LANGUAGE TypeOperators       #-}

module Blockchain.Event
  ( module Blockchain.EventModel,
    handleEvents,
    handleGossipedTransactions,
    getNewSyncFetch,
    syncFetchTask,
    requestedHeaderNumbers,
  )
where

import           BlockApps.Logging
import           Blockchain.Blockstanbul.Authentication (authenticate, bodyMatchesHeader, isHistoricBlock, verifyCommitmentSeal)
import           Blockchain.Blockstanbul.Messages      (InEvent (IMsg), MessageKind (PreprepareK), TrustedMessage (Commit, Preprepare), View (..), WireMessage (..), categorize, messageView, wireMessageId)
import           Blockchain.Blockstanbul               (blockstanbulSender)
import           Blockchain.Context
import           Blockchain.Data.Block
import qualified Blockchain.Data.BlockHeader           as BlockHeader
import           Blockchain.Data.Control               (P2PCNC (..))
import           Blockchain.Data.PubKey
import           Blockchain.Data.Transaction           (Transaction)
import           Blockchain.Data.TransactionIntake
import qualified Blockchain.Data.TXOrigin              as Origin
import           Blockchain.Data.Wire
import           Blockchain.EthConf (ethConf, networkConfig, p2pConfig)
import qualified Blockchain.EthConf.Model as Conf
import           Blockchain.EventException
import           Blockchain.EventModel
import           Blockchain.HeaderCache
import           Blockchain.Model.SyncState
import           Blockchain.Strato.Model.Address        (Address)
import           Blockchain.Strato.Model.Validator      (Validator (..))
import           Blockchain.Model.SyncTask
import           Blockchain.Model.WrappedBlock
import           Blockchain.Sequencer.Event
import           Blockchain.Strato.Discovery.Data.Peer
import           Blockchain.Strato.Model.Class
import           Blockchain.Strato.Model.MicroTime
import           Blockchain.SyncDB
import           Control.Monad
import           Control.Monad.Composable.BlockDB (getBlockBodies, getBlockHeader, getCanonicalBlockHeaders)
import           Control.Monad.Change.Alter
import           Control.Monad.Change.Modify           hiding (awaitForever,
                                                        get, put, yield)
import qualified Control.Monad.Change.Modify           as Mod (get)
import           Control.Monad.IO.Class
import           Control.Monad.State
import qualified Data.ByteString.Base16                as BC16
import qualified Data.ByteString.Char8                 as BS8
import           Data.Conduit
import           Data.List                             hiding (insert, lookup)
import qualified Data.Map.Strict                       as M
import           Data.Maybe                            (catMaybes, isJust)
import qualified Data.Text                             as T
import           Data.Time.Clock
import           Debug.Trace                           (trace)
import           Prelude                               hiding (lookup)
import           Text.Format
import           Text.Printf
--import           Text.ShortDescription
import           Text.Tools
import           UnliftIO.Exception

-- | The block numbers a GetBlockHeaders request is answered with: up to the
-- request's maximum (capped at @cap@, maxReturnedHeaders) from @start@, @skip@
-- apart. Only these are looked up. The skip is the peer's to choose, and
-- expanding all (1 + skip) * maximum numbers first let one request allocate
-- without bound.
requestedHeaderNumbers :: Int -> Integer -> Int -> Int -> [Integer]
requestedHeaderNumbers cap start max' skip' =
  take (min cap max') [start, start + 1 + toInteger skip' ..]

peerString :: PPeer -> String
peerString peer = key ++ "@" ++ format (pPeerHost peer) ++ ":" ++ show (pPeerTcpPort peer)
  where
    key = p2s (pPeerPubkey peer)
    p2s (Just p) = BS8.unpack . BC16.encode $ pointToBytes p
    p2s _        = ""

yieldR :: Monad m => a -> ConduitT i (Either e a) m ()
yieldR = yield . Right

yieldL :: Monad m => e -> ConduitT i (Either e a) m ()
yieldL = yield . Left

-- | Transactions gossiped by a peer. One with a malformed envelope is dropped
-- here, before it is published to this node's stream or passed on.
handleGossipedTransactions ::
  ( MonadIO m,
    MonadLogger m,
    Modifiable ActionTimestamp m,
    HasPeerClaims m,
    Modifiable BestSequencedBlock m
  ) =>
  IntakeRules -> PPeer -> [Transaction] -> ConduitM i (Either P2PCNC Message) m ()
handleGossipedTransactions intakeRules peer gossiped = do
    lift stampActionTimestamp
    worldNumber <- lift worldBestNumber
    BestSequencedBlock _ myNumber _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
    if worldNumber - myNumber > txGossipCatchupWindow
      then
        $logDebugS "handleEvents/Transactions" . T.pack $
          "Ignoring " ++ show (length gossiped) ++ " gossiped transaction(s) from " ++ peerString peer
            ++ "; still " ++ show (worldNumber - myNumber) ++ " blocks behind the tip"
      else do
        (txs, refused) <- liftIO $ partitionIntake intakeRules id gossiped
        -- Counts and fixed labels only, so the log line stays one line.
        unless (null refused) $
          $logWarnS "handleEvents/Transactions" . T.pack $
            "Dropping " ++ show (length refused) ++ " malformed transaction(s) from " ++ peerString peer
              ++ ": " ++ intercalate ", " (T.unpack . intakeRejectionLabel . snd <$> refused)
        $logDebugS "handleEvents/Transactions" . T.pack $ "Got " ++ show (length txs) ++ " transaction(s) from" ++ peerString peer ++ ", they are " ++ intercalate "\n" (format <$> txs)
        let txo = Origin.PeerString (peerString peer)
        ts <- liftIO getCurrentMicrotime
        let ingestTxs = IETx ts . IngestTx txo <$> txs
        -- As before when nothing was refused; nothing to publish when everything was.
        unless (null txs && not (null refused)) $
          yieldL $ ToUnseq ingestTxs

handleEvents :: MonadP2P m => PPeer -> ConduitM Event (Either P2PCNC Message) m ()
handleEvents peer = awaitForever $ \case
  MsgEvt Hello {} -> error "A hello message appeared after the handshake"
  MsgEvt Status {} -> error "A status message appeared after the handshake"
  MsgEvt Ping -> do
    lift keepAlive
    yieldR Pong
  MsgEvt Pong -> lift keepAlive
  MsgEvt (Transactions txs) -> handleGossipedTransactions nodeIntakeRules peer txs
  MsgEvt (NewBlock block' _) -> do
    lift stampActionTimestamp
    $logInfoS "handleEvents/NewBlock" "newBlock"
    let sha = blockHash block'
    let header = blockHeader block'
    let num = blockHeaderBlockNumber header
    let parentHash' = blockHeaderParentHash header
    claimed <- lift peerBestNumber
    when (num > claimed) . lift . claimPeerBest (pPeerHost peer) $ BestBlock sha num
    parentHeader <- lift $ getBlockHeader parentHash'
    case parentHeader of
      Nothing -> do
        BestSequencedBlock _ bestBlockNum _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
        let fetchNumber = alignFetchNumber $ bestBlockNum + 1
        -- Debounced: while we are far behind, every gossiped block misses its
        -- parent, and one 500-header request per gossiped block buries the
        -- BlockBodies responses we actually need.
        shouldFetch <- lift $ getCurrentSyncTask >>= maybe (tryResyncFrom fetchNumber) (const $ pure False)
        when shouldFetch $ do
          $logInfoS "handleEvents/NewBlock" $ T.pack $ "newBlock :: fetchNumber is " ++ show fetchNumber
          $logInfoS "handleEvents/NewBlock" "#### New block is missing its parent, I am resyncing"
          assignTaskAndRequestBlocks peer
      Just _ -> do
        let ingestBlock = IEBlock $ blockToIngestBlock (Origin.PeerString $ peerString peer) block'
        yieldL $ ToUnseq [ingestBlock]
  MsgEvt (NewBlockHashes _) -> do
    lift stampActionTimestamp
    BestSequencedBlock _ bestBlockNum _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
    let fetchNumber = alignFetchNumber $ bestBlockNum + 1
    shouldFetch <- lift $ getCurrentSyncTask >>= maybe (tryResyncFrom fetchNumber) (const $ pure False)
    when shouldFetch $ do
      $logInfoS "handleEvents/NewBlockHashes" $ T.pack $ "newBlockHashes :: fetchNumber is " ++ show fetchNumber
      assignTaskAndRequestBlocks peer
  MsgEvt (GetBlockHeaders (BlockNumber start) max' skip' dir) -> do
    lift stampActionTimestamp
    start' <- case dir of
      Reverse -> return $ if start > fromIntegral max' then start - fromIntegral max' else 1
      Forward -> return start
    chain <- fmap M.toList . lift . getCanonicalBlockHeaders $ requestedHeaderNumbers (Conf.maxReturnedHeaders (p2pConfig ethConf)) start' max' skip'
    when (null chain) $
      $logInfoS "handleEvents/GetBlockHeaders" $
        T.concat
          [ "Warning: A peer requested blocks starting at #",
            T.pack $ show start,
            ", but we don't have these in our canonical chain....",
            " I don't know what to do, so I am returning a blank response.",
            " This may indicate something unhealthy in the network."
          ]
    yieldR . BlockHeaders $ morphBlockHeader . snd <$> chain
  MsgEvt (GetBlockHeaders (BlockHash start) max' skip' dir) -> do
    lift stampActionTimestamp
    maybeHeader <- lift $ getBlockHeader start
    case maybeHeader of
      Nothing -> yieldR (BlockBodies [])
      Just head' -> do
        let num = blockHeaderBlockNumber head'
            start' = case dir of
              Forward -> num
              Reverse ->
                if num > fromIntegral max'
                  then num - fromIntegral max'
                  else 1
        chain <- fmap M.toList . lift . getCanonicalBlockHeaders $ requestedHeaderNumbers (Conf.maxReturnedHeaders (p2pConfig ethConf)) start' max' skip'
        yieldR . BlockHeaders $ morphBlockHeader . snd <$> chain
  MsgEvt (BlockHeaders bHeaders) -> do
    lift stampActionTimestamp

    let headers = morphBlockHeader <$> bHeaders

    -- Asked for headers and sent none: whatever height this peer claimed, it has
    -- nothing for us, so stop treating it as ahead until it announces a block.
    when (null headers) $ do
      BestSequencedBlock myHash myNumber _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
      claimed <- lift peerBestNumber
      when (claimed > myNumber) . lift . claimPeerBest (pPeerHost peer) $ BestBlock myHash myNumber

    bodyRequestAlreadyActive <- lift isBodyRequestActive

    lift $ addToHeaderCache headers

    unless bodyRequestAlreadyActive $ do
      bodyHashes' <- lift getBodiesToFetch
      -- An empty fetch list means nothing was queued; asking a peer for zero
      -- bodies just burns a round trip (it dutifully answers BlockBodies []),
      -- which is why the BlockBodies handler below already guards on this.
      unless (null bodyHashes') . yieldR $ GetBlockBodies bodyHashes'




  -- todo: seems like geth and parity will send bodies on a best-effort, skipping shas they doesnt have
  -- todo: e.g. if they have bodies for Keccak256s [1, 2, 4, 7, 8, 9] and you request [1..10] you'll get
  -- todo: bodies [1, 2, 4, 7, 8, 9] and have to correlate the bodies to the headers yourself
  -- todo: it doesn't seem like we support that behavior very well yet, so we'll just stop sending
  -- todo: blocks once we can't find one. this way we can always correlate header to body in
  -- todo: `(MsgEvt (BlockBodies bodies))` with something akin to `zipWith getHeader shas bodies`
  -- todo: our ideal scenario behavior would be returning something like [1, 2, [], 4, [], [], 7, 8, 9, []]
  -- todo: but alas, the devs hate us.
  -- todo: instead, we'd just return [1, 2] in this case, and hope the peer re-requests the missing blocks from
  -- todo: someone else or us at a later time
  MsgEvt (GetBlockBodies []) -> do
    lift stampActionTimestamp
    yieldR (BlockBodies []) -- todo parity bans peers when they do this. should we?
  MsgEvt (GetBlockBodies shas') -> do
    lift stampActionTimestamp
    let shas = take (Conf.maxReturnedHeaders (p2pConfig ethConf)) shas'
    blocks <- lift $ getBlockBodies shas
    let bodies = catMaybes . takeWhile isJust $ map (`M.lookup` blocks) shas
    yieldR . BlockBodies $ map (\txs -> (txs, [])) bodies

  -- todo: support the "best effort" behavior that everyone uses for bodies they dont have (mentioned above
  -- todo:
  MsgEvt (BlockBodies []) -> () <$ lift stampActionTimestamp
  MsgEvt (BlockBodies bodies) -> do
    lift stampActionTimestamp

    blocks' <- lift $ recombineBlocksFromCache bodies

    yieldL . ToUnseq $ IEBlock . blockToIngestBlock (Origin.PeerString $ peerString peer) <$> blocks'

    mCurrentSyncTask <- lift $ getCurrentSyncTask
    let maxBlockNumber :: Integer
        maxBlockNumber = maximum . (0:) $ map (BlockHeader.number . blockBlockData) blocks'

    peerNumber <- lift peerBestNumber

    maybeFetchNumber <- case mCurrentSyncTask of
      -- Requested while holding no task (tip-following recovery, or the task
      -- was marked NotReady meanwhile): nothing to account them to or continue.
      Nothing -> return Nothing
      Just currentSyncTask ->
        if maxBlockNumber >= 1000 * fromIntegral (syncTaskChiliad currentSyncTask) + 999
          then do
            $logInfoS "handleEvents/BlockBodies" $ T.pack $ "downloaded up to block header " ++ show maxBlockNumber ++ ", we have finished loading chiliad #" ++ show (syncTaskChiliad currentSyncTask)
            lift $ setSyncTaskFinished currentSyncTask

            $logInfoS "serverHandshake" $ T.pack $ "Attempting to get a new sync task, highest block number is " ++ show peerNumber

            BestSequencedBlock _ myNumber _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
            newSyncFetch <- lift $ getNewSyncFetch peer myNumber peerNumber
            $logInfoS "handleEvents/BlockBodies" $ T.pack $ "new SyncTask: " ++ show (fst <$> newSyncFetch)
            return newSyncFetch
          else do
            $logInfoS "handleEvents/BlockBodies" $ T.pack $ "downloaded up to block " ++ show maxBlockNumber ++ ", we are still working on  chiliad #" ++ show (syncTaskChiliad currentSyncTask)
            return $ Just (currentSyncTask, maxBlockNumber + 1)

    $logInfoS "handleEvents/BlockBodies" $ T.pack $ "blockHeaders :: maybeFetchNumber is " ++ show (snd <$> maybeFetchNumber)

    bodyHashes' <- lift getBodiesToFetch

    if null bodyHashes'
      then do -- all the block bodies have been sent, let's try to download more headers
      case maybeFetchNumber of
        Nothing ->
          $logInfoS "handleEvents/BlockBodies" $ T.pack $ "No new sync tasks available, done downloading"
        Just (task, fetchNumber) | fetchNumber <= peerNumber -> syncFetchTask task fetchNumber
        Just (task, _) -> do
          $logInfoS "handleEvents/BlockBodies" $ T.pack $ "remaining blocks in chiliad #" ++ show (syncTaskChiliad task) ++ " are higher than the world best block, marking that chiliad as 'NotReady'"
          lift setSyncTaskNotReady
      else do
        yieldR $ GetBlockBodies bodyHashes'

  MsgEvt (Blockstanbul wm@(WireMessage auth tm)) -> do
    -- Only a message signed by a current validator goes further, and at most
    -- maxPbftMessagesPerSecond per connection, counted before anything is looked
    -- up or recovered. Anyone can send one, and each would otherwise reach the
    -- sequencer and push real messages out of the seen-message caches. What the
    -- signature does not cover must check out as well, or copies altered there
    -- would pass as new messages: a PREPREPARE's body against its header (and it
    -- carries no commit seals yet), and a COMMIT's seal against its sender.
    admitted <- lift admitPbftMessage
    if not admitted
      then $logDebugS "handleEvents/Blockstanbul" . T.pack $ "Dropping a consensus message from " ++ peerString peer ++ ": over " ++ show maxPbftMessagesPerSecond ++ " this second"
      else do
        BestSequencedBlock _ myNumber validators _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
        signed <- authenticate (Conf.networkID $ networkConfig ethConf) (IMsg auth tm)
        let sender' = blockstanbulSender wm
            unsignedPartsHold = case tm of
              Preprepare _ blk -> bodyMatchesHeader blk && not (isHistoricBlock blk)
              Commit _ di seal -> (verifyCommitmentSeal di seal :: Either String Address) == Right sender'
              _ -> True
            -- A view's sequence is the last committed block and its votes are
            -- for the next, so a message below this node's last block is about
            -- a decided block. Only an old PREPREPARE still means something (its
            -- proposer is behind: LeadFound); old votes change nothing, so they
            -- are dropped here.
            decided = toInteger (_sequence $ messageView tm) < myNumber
        -- Cheapest test first: a sender outside the set costs no signature
        -- recovery, and no trie rebuild or seal recovery for the unsigned parts.
        if not (Validator sender' `elem` validators && signed && unsignedPartsHold)
          then $logDebugS "handleEvents/Blockstanbul" . T.pack $ "Dropping a consensus message from " ++ peerString peer ++ " not signed by a current validator"
          else if decided && categorize tm /= PreprepareK
          then $logDebugS "handleEvents/Blockstanbul" . T.pack $ "Dropping a vote on decided block #" ++ show (_sequence (messageView tm) + 1) ++ " from " ++ peerString peer
          else do
            lift $ do
              stampActionTimestamp
              setPeerAddrIfUnset $ blockstanbulSender wm
              peerAddr <- unPeerAddress <$> access (Proxy @PeerAddress)
              $logInfoS "handleEvents/Blockstanbul" . T.pack $ "blockstanbulPeerAddr: " ++ show peerAddr
            let msgHash = wireMessageId wm
            lift $ insert (Proxy @(Proxy (Outbound WireMessage))) (pPeerHost peer, msgHash) Proxy
            -- The sequencer passes each validator's round change for a new
            -- round, and its first vote in a view, on to every peer. Unbounded,
            -- a seated validator signing round changes for one far round after
            -- another had every honest node relay them all to all its peers,
            -- filling each link's maxPbftMessagesPerSecond and pushing honest
            -- votes past it. So each validator gets maxPbftMessagesPerSigner of
            -- this node's second. An old PREPREPARE is not counted: none is
            -- passed on, and counting them would let anyone replay a
            -- proposer's old proposals to use up its share.
            lift (admitConsensusMessage msgHash $ if decided then Nothing else Just sender') >>= \case
              Duplicate ->
                $logInfoS "handleEvents/Blockstanbul" . T.pack $
                  concat
                    [ "Already seen inbound wire message ",
                      format msgHash,
                      ". Not forwarding to Sequencer."
                    ]
              OverBudget ->
                $logDebugS "handleEvents/Blockstanbul" . T.pack $
                  "Dropping a consensus message signed by " ++ format sender' ++ ": over " ++ show maxPbftMessagesPerSigner ++ " from that validator this second"
              Admitted -> do
                $logInfoS "handleEvents/Blockstanbul" . T.pack $
                  concat
                    [ "First time seeing inbound wire message ",
                      format msgHash,
                      ". Forwarding to Sequencer."
                    ]
                yieldL $ ToUnseq [IEBlockstanbul wm]

  -- private chains
  MsgEvt (GetChainDetails _) -> return ()
  MsgEvt (ChainDetails _) -> return ()

  -- Each requested node is a lookup in the VM's main loop, so a peer gets only
  -- so many a second (see admitMPNodes).
  MsgEvt (GetMPNodes srs) -> do
    admitted <- lift $ admitMPNodes srs
    unless (null admitted) $ do
      let txo = Origin.PeerString (peerString peer)
      yieldL $ ToUnseq [IEGetMPNodesRequest txo admitted]
  MsgEvt (MPNodes nds) -> do
    yieldL $ ToUnseq [IEMPNodesReceived nds]
  MsgEvt (Disconnect _) -> do
    $logInfoS "handleEvents/Disconnect" "Disconnect event received in Event handler"
    throwIO PeerDisconnected
  NewSeqEvent oe -> case oe of
    P2pBlock b -> do
      when (shouldSend peer $ obOrigin b) $ do
        worldNumber <- lift worldBestNumber
        -- Debug: this fires once per (committed block x peer connection); a
        -- from-genesis sync logged 594k of these lines.
        $logDebugS "handleEvents/P2pBlock" . T.pack $ "World Number: " ++ show worldNumber
        when (BlockHeader.number (obBlockData b) >= worldNumber) $ do
          $logInfoS "handleEvents/P2pBlock" . T.pack $ "yielding new block: " ++ show (BlockHeader.number . blockBlockData . outputBlockToBlock $ b)
          yieldR $ NewBlock (outputBlockToBlock b) 0
    P2pTx tx -> do
      when (shouldSend peer $ otOrigin tx) $ do
        $logInfoS "handleEvents/P2pTx" $ T.pack $ "sending Transaction " ++ format (otHash tx)
        $logDebugS "handleEvents/P2pTx" . T.pack $ "the transaction was: " ++ format tx
        yieldR $ Transactions [otBaseTx tx]

    P2pBlockstanbul msg -> do
      {-
      lift (fmap getChainMemberFromX509 <$> getPeerX509 peer) >>= \case
        Nothing ->
          $logDebugS "handleEvents/P2pBlockstanbul" . T.pack $
            concat
              [ "Peer ",
                show (pPeerIp peer),
                " does not have a registered certificate"
              ]
        Just cm ->
          maybe False unIsValidator <$> lift (select (Proxy @IsValidator) cm) >>= \case
            False ->
              $logDebugS "handleEvents/P2pBlockstanbul" . T.pack $
                concat
                  [ "Peer ",
                    show (pPeerIp peer),
                    " is not a validator"
                  ]
            True -> do
-}
              let outbound = Blockstanbul msg
              $logDebugS "handleEvents/P2pBlockstanbul" . T.pack $ "Outgoing mesage: " ++ show outbound
              let !msgHash = wireMessageId msg
              lift $ insert (Proxy @(Proxy (Inbound WireMessage))) msgHash Proxy
              msgExists <- lift $ exists (Proxy @(Proxy (Outbound WireMessage))) (pPeerHost peer, msgHash)
              if msgExists
                then
                  $logInfoS "handleEvents/P2pBlockstanbul" $
                    T.concat
                      [ "Already seen outbound wire message ",
                        T.pack (format msgHash),
                        ". Not forwarding to peer ",
                        T.pack $ format $ pPeerHost peer
                      ]
                else do
                  $logInfoS "handleEvents/P2pBlockstanbul" $
                    T.concat
                      [ "First time seeing outbound wire message ",
                        T.pack (format msgHash),
                        ". Forwarding to peer ",
                        T.pack $ format $ pPeerHost peer
                      ]
                  let !ip = pPeerHost peer
                  lift $ insert (Proxy @(Proxy (Outbound WireMessage))) (ip, msgHash) Proxy
                  yieldR outbound
    P2pAskForBlocks start _ _ -> do
      -- Debounced for the same reason as the missing-parent resync: while the
      -- sequencer sits at block N, every blockstanbul message from an ahead
      -- peer makes it emit GapFound, and this handler fans an identical
      -- 500-header request out to EVERY connection. Measured on a syncing
      -- node: 8k header requests covering only 118 distinct numbers, the worst
      -- repeated 1,422 times. The longer a stall lasted, the harder p2p
      -- flooded itself, which is what kept the stall going.
      let start' = alignFetchNumber start
      shouldFetch <- lift $ getCurrentSyncTask >>= maybe (tryResyncFrom start') (const $ pure False)
      when shouldFetch $ do
        $logDebugS "handleEvents/P2pAskForBlocks" . T.pack $ "syncFetch: " ++ show start'
        -- @start@ is the block after our sequenced tip, so its chiliad is
        -- never really done, whatever the sync_task table says.
        lift . reopenSyncTask $ start `div` 1000
        assignTaskAndRequestBlocks peer
    P2pPushBlocks start end p -> do
      ss <- lift $ shouldSendToPeer p
      when ss $ do
        let count = min (Conf.maxReturnedHeaders (p2pConfig ethConf)) . fromIntegral $ end - start + 1
        chain <- fmap M.toList . lift . getCanonicalBlockHeaders $ take count [start ..]
        when (null chain) $
          $logErrorS "handleEvents/P2pPushBlocks" . T.pack $
            printf
              "Blockstanbul believes we have blocks for [%d..%d], they are not found in SQL"
              start
              end
        let outbound = BlockHeaders $ morphBlockHeader . snd <$> chain
        $logDebugS "handleEvents/P2pPushBlocks" . T.pack $ "Outgoing message: " ++ show outbound
        yieldR outbound
    P2pGetMPNodes srs -> yieldR $ GetMPNodes srs
    P2pMPNodesResponse o nds -> when (shouldRespond peer o) . yieldR $ MPNodes nds
  TimerEvt -> do
    peerNumber <- lift peerBestNumber
    BestSequencedBlock _ myNumber _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
    let syncDone = if peerNumber >= 0 then Just (myNumber >= peerNumber) else Nothing
    unless (syncDone == Just True) $ do
      maybeSyncTask <- lift getCurrentSyncTask
      case maybeSyncTask of
        Just _ -> return () -- Already have a task, do nothing
        Nothing -> do
          $logInfoS "serverHandshake" $ T.pack $ "Attempting to get a new sync task, highest block number is " ++ show peerNumber
          maybeNewSyncFetch <- lift $ getNewSyncFetch peer myNumber peerNumber
          $logInfoS "TimerEvt" $ T.pack $ "I've grabbed a new syncTask: " ++ show (fst <$> maybeNewSyncFetch)
          case maybeNewSyncFetch of
            Nothing -> return ()
            Just (task, fetchNumber) -> syncFetchTask task fetchNumber

    maybeOldTS <- unActionTimestamp <$> lift getActionTimestamp
    case maybeOldTS of
      Just oldTS -> do
        ts <- liftIO getCurrentTime
        let diffTime = ts `diffUTCTime` oldTS
        liftIO $ setTitle $ "timer: " ++ show (fromIntegral (Conf.connectionTimeout (p2pConfig ethConf)) - diffTime)
        -- An idle chain sends nothing for minutes. Ping a quiet peer from half
        -- the timeout on, so a live link is kept by its Pong instead of being
        -- dropped as UselessPeer and backed off for hours.
        when (diffTime > fromIntegral (Conf.connectionTimeout (p2pConfig ethConf)) / 2) $
          yieldR Ping
        when (diffTime > fromIntegral (Conf.connectionTimeout (p2pConfig ethConf))) $ do
          yieldR $ Disconnect UselessPeer
          liftIO $ setTitle "timer timed out!"
          throwIO PeerNonResponsive
      Nothing -> do
        $logInfoS "TimerEvt" $ T.pack "Timestamp is not set"
        return ()
    yieldL TXQueueTimeout
  AbortEvt reason -> do
    $logInfoS "handleEvents/AbortEvt" . T.pack $ "Received AbortEvt: " ++ reason
    yieldR $ Disconnect AlreadyConnected

-- | A Ping or Pong keeps an idle link open, but not one holding a sync task:
-- that link has to deliver headers or bodies, or time out so the task can go to
-- another peer. A caught-up link holds none (its last chiliad is marked NotReady).
keepAlive :: (MonadIO m, Modifiable ActionTimestamp m, HasSyncDB m) => m ()
keepAlive = getCurrentSyncTask >>= maybe stampActionTimestamp (const $ pure ())

-- | How close to the tip we have to be before gossiped transactions are worth
-- forwarding to the sequencer.
--
-- While a node is far behind, every gossiped transaction is one the sequencer
-- cannot use yet: it will arrive again inside a block during sync, and in the
-- meantime the sequencer pays an ECDSA signer recovery and a dedup lookup for
-- each one (plus this handler formatting every transaction into the log).
-- Being a block from the tip is not required — the mempool only has to be warm
-- by the time we actually catch up.
txGossipCatchupWindow :: Integer
txGossipCatchupWindow = 1000

-- | Snap a gossip-driven fetch start down to a fixed 'maxReturnedHeaders'
-- boundary.
--
-- The entry points below each derive a start from live local state (our
-- sequenced tip, or the sequencer's gap), so two connections entering the same
-- region a moment apart ask for e.g. 295466 and 295478. Those are different
-- numbers, so 'tryResyncFrom' sees them as different work and lets BOTH
-- through, and both then download almost exactly the same 500 blocks —
-- observed as ranges (295466:295965) and (295478:295946) fetched side by side.
-- Snapping to a boundary turns them into the same request, which is what lets
-- the gate actually collapse them.
--
-- Aligning downwards is cheap: 'addToHeaderCache' prunes headers at or below
-- the sequenced tip, so the few hundred extra headers are dropped before they
-- can turn into extra body fetches. Only these gossip entry points are
-- aligned; the BlockBodies continuation is a per-connection forward walk that
-- does not collide with other peers, and snapping it backwards would re-fetch
-- the batch it just finished.
alignFetchNumber :: Integer -> Integer
alignFetchNumber n = (max 0 n `div` step) * step
  where
    step = fromIntegral . max 1 $ Conf.maxReturnedHeaders (p2pConfig ethConf)

assignTaskAndRequestBlocks :: MonadP2P m => PPeer -> ConduitM Event (Either P2PCNC Message) m ()
assignTaskAndRequestBlocks peer = do
  peerNumber <- lift peerBestNumber
  BestSequencedBlock _ myNumber _ _ _ <- lift $ Mod.get (Proxy @BestSequencedBlock)
  syncFetch' <- lift $ getNewSyncFetch peer myNumber peerNumber
  $logInfoS "assignTaskAndRequestBlocks" $ T.pack $ "new SyncTask: " ++ show (fst <$> syncFetch')
  forM_ syncFetch' $ \(task, fetchNumber) -> syncFetchTask task fetchNumber

-- | Take a new sync task for this peer, with the block to start downloading
-- it from: the first block of its chiliad above our sequenced tip.
--
-- Starting at the chiliad boundary re-requests headers we already have. The
-- header cache drops every header at or below the tip, so no bodies are
-- requested, the BlockBodies continuation never runs, and a minute later the
-- task is handed to the next peer to repeat the same request. A node restored
-- from a snapshot mid-chiliad sat in that loop until it was asked for the
-- missing blocks by hand.
--
-- A chiliad we have already sequenced in full has nothing left to download,
-- so no fetch could ever finish it; it is marked finished here and the next
-- one taken instead. These appear when the sync_task table lags the chain,
-- e.g. chiliads handed out while we were in sync.
getNewSyncFetch ::
  (Monad m, HasSyncDB m) =>
  PPeer ->
  Integer ->
  Integer ->
  m (Maybe (SyncTask, Integer))
getNewSyncFetch peer myBest peerNumber =
  getNewSyncTask (pPeerHost peer) peerNumber >>= \case
    Nothing -> pure Nothing
    Just task
      | myBest >= chiliadStart + 999 -> do
          setSyncTaskFinished task
          getNewSyncFetch peer myBest peerNumber
      | otherwise -> pure $ Just (task, max chiliadStart (myBest + 1))
      where
        chiliadStart = 1000 * fromIntegral (syncTaskChiliad task)

-- | Fetch a sync task's headers from @start@, never past the end of its
-- chiliad: the batch of bodies that reaches the end finishes the task, and
-- bodies beyond it would arrive with no task to account them to.
syncFetchTask ::
  ( MonadIO m,
    Modifiable ActionTimestamp m
  ) =>
  SyncTask ->
  Integer ->
  ConduitM Event (Either P2PCNC Message) m ()
syncFetchTask task start = do
  let chiliadEnd = 1000 * fromIntegral (syncTaskChiliad task) + 999
      count = min (Conf.maxReturnedHeaders (p2pConfig ethConf)) (fromIntegral $ chiliadEnd - start + 1)
  yieldR $ GetBlockHeaders (BlockNumber start) count 0 Forward
  lift stampActionTimestamp

shouldRespond :: PPeer -> Origin.TXOrigin -> Bool
shouldRespond peer txo = case txo of
  Origin.PeerString ps -> ps == peerString peer
  _                    -> False

shouldSend :: PPeer -> Origin.TXOrigin -> Bool
shouldSend peer txo = case txo of
  Origin.PeerString ps -> ps /= peerString peer
  Origin.API -> True
  Origin.BlockHash _ -> False
  Origin.Direct -> True
  Origin.Quarry -> True -- this should never reach this far anyway
  Origin.Morphism ->
    -- probably means it was converted, see if this is a problem
    trace "NewTx of type Morphism came in. Should this even happen?" True
  Origin.Blockstanbul -> True
