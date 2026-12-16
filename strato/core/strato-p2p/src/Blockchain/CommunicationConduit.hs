{-# LANGUAGE FlexibleContexts  #-}
{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE MonoLocalBinds    #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes        #-}
{-# LANGUAGE TemplateHaskell   #-}
{-# LANGUAGE TypeApplications  #-}
{-# LANGUAGE TypeOperators     #-}

module Blockchain.CommunicationConduit
  ( handleMsgServerConduit,
    handleMsgClientConduit,
    bytesToMessages,
    debounceTxSendsAndUnseq,
    messageToBytes,
    ethVersion,
    maxMessageItems,
    rlpItemsAtMost,
    isValidatorKey
  )
where

import           BlockApps.Logging
import           Blockchain.Context
import           Strato.Version (stratoVersion)
import           Blockchain.Data.Control               (P2PCNC (..))
import           Blockchain.Data.RLP
import           Blockchain.Data.Wire                  as W
import           Blockchain.Event
import           Blockchain.EventException
import           Blockchain.Frame
import           Blockchain.Metrics
import           Blockchain.Data.PubKey                (pointToBytes)
import           Blockchain.Model.SyncState
import           Blockchain.Strato.Model.Address       (fromPublicKey)
import qualified Blockchain.Strato.Model.Secp256k1     as Secp256k1
import           Blockchain.Strato.Model.Validator     (Validator (..))
import           Blockchain.Participation
import           Blockchain.Sequencer.Event
import           Blockchain.Strato.Discovery.Data.Peer
import           Blockchain.EthConf (ethConf, networkConfig, p2pConfig)
import qualified Blockchain.EthConf.Model as Conf
import           Blockchain.Strato.Model.Util
import           Blockchain.SyncDB
import           Blockchain.Threads
import           Conduit
import           Control.Monad                         (forM_, forever, unless, when)
import qualified Control.Monad.Change.Modify           as Mod
import           Crypto.Types.PubKey.ECC
import           Data.Bits                             (shiftL)
import qualified Data.ByteString                       as B
import qualified Data.ByteString.Char8                 as BC
import qualified Data.Conduit.Binary                   as CB
import           Data.List                             (foldl')
import           Data.List.Split
import           Data.Maybe
import qualified Data.Text                             as T
import           Text.Printf
import           Text.ShortDescription
import           UnliftIO.Exception
import           UnliftIO.STM

ethVersion :: Int
ethVersion = 63
{-# INLINE ethVersion #-}

blockstanbulVersion :: Int
blockstanbulVersion = 1


debounceTxSendsAndUnseq :: (MonadIO m, m `Mod.Outputs` [IngestEvent]) => ConduitT (Either P2PCNC Message) Message m ()
debounceTxSendsAndUnseq = do
  txq <- atomically $ newTBQueue 10000
  let flushTxs = do
        txs <- atomically $ flushTBQueue txq
        recordEmptyQueue
        yieldMany . map W.Transactions $ chunksOf 100 txs
  awaitForever $ \case
    Right (W.Transactions txs) -> do
      -- This thread is also the only one that empties the queue, so it
      -- flushes a full queue itself: blocked writing to it, it would wait
      -- forever and take the connection down.
      forM_ txs $ \tx -> do
        full <- atomically $ isFullTBQueue txq
        when full flushTxs
        atomically $ writeTBQueue txq tx
        recordQueuedTxs [tx]
    Right other -> yield other
    Left TXQueueTimeout -> flushTxs
    Left (ToUnseq ie) -> lift $ Mod.output ie

handleMsgClientConduit ::
  MonadP2P m =>
  Point ->
  PPeer ->
  ConduitM Event (Either P2PCNC Message) m ()
handleMsgClientConduit myId peer = do
  $logDebugS "handleMsgClientConduit" "<waving hand emoji>"

  lift clearAllSyncTasks

  yield $
    Right
      Hello
        { version = 4,
          clientId = "STRATO/v" ++ stratoVersion ++ "/linux/Haskell",
          capability =
            [ ETH . fromIntegral $ ethVersion,
              IST . fromIntegral $ blockstanbulVersion
            ],
          port = 0,
          nodeId = myId
        }
  $logDebugS "handleMsgClientConduit" "about to parse message"
  awaitMsgWithin handshakeWaitSeconds >>= \case
    Just Hello {} ->
      yield
        =<< lift
          ( Mod.get (Mod.Proxy @BestSequencedBlock) >>= \(BestSequencedBlock bHash highestBlockNum' _ _ _) -> do
              (GenesisBlockHash genHash) <- Mod.access (Mod.Proxy @GenesisBlockHash)
              let s = Status
                      { protocolVersion = fromIntegral ethVersion,
                        networkID = Conf.networkID (networkConfig ethConf),
                        highestBlockNum = highestBlockNum',
                        latestHash = bHash,
                        genesisHash = genHash
                      }
              return $ Right s
          )
    other -> assertHandshake other
  awaitMsgWithin handshakeWaitSeconds >>= \case
    Just Status {protocolVersion = ver, highestBlockNum = highestBlockNum', genesisHash = peerGH, latestHash = peerBestHash, networkID = networkID'} -> do
      (GenesisBlockHash genHash) <- lift $ Mod.access (Mod.Proxy @GenesisBlockHash)
      when (peerGH /= genHash) $ throwIO WrongGenesisBlock
      when (networkID' /= Conf.networkID (networkConfig ethConf)) $ throwIO NetworkIDMismatch
      -- starting at protocol version 63, total difficulty is exactly block number (not 8192 more)
      let highestBlockNum'' = if ver < 63 then highestBlockNum' - 8192 else highestBlockNum'
      lift . updatePeerLastBestBlockHash peer $ PeerLastBestBlockHash peerBestHash
      lift . claimPeerBest (pPeerHost peer) $ BestBlock peerBestHash highestBlockNum''
      startSyncTask peer highestBlockNum''

      lift stampActionTimestamp
    other -> assertHandshake other
  handleEvents peer .| filterMC (either (const $ return True) checkOutbound)

handleMsgServerConduit ::
  MonadP2P m =>
  Point ->
  PPeer ->
  m () ->
  ConduitM Event (Either P2PCNC Message) m ()
handleMsgServerConduit myPubkey peer markEstablished = do
  $logDebugS "handleMsgServerConduit" "about to parse message"

  lift clearAllSyncTasks

  awaitMsgWithin handshakeWaitSeconds >>= \case
    Just Hello {} -> do
      $logInfoS "handshake/Hello{}" "received hello"
      -- The key from the RLPx handshake is only a claim until the first frame
      -- authenticates it, which this Hello just did. A peer presenting our own
      -- key is either this node dialing its own public address or another
      -- node running with this node's key; neither may be handed a sync task.
      -- This is the only place that bans for it: a self-dial always lands
      -- here, and only here is the key proven rather than claimed.
      when (pPeerPubkey peer == Just myPubkey) $ throwIO SelfConnection

      -- Only now does this connection count as an established peer, so the
      -- limit is the number of peers whose Hello has proven their key. A
      -- connection still in its handshake holds no slot and takes none from
      -- anyone else.
      lift markEstablished
      numActivePeers <- liftIO countEstablishedPeers
      validators <- lift $ bestSequencedBlockValidators <$> Mod.get (Mod.Proxy @BestSequencedBlock)

      -- A validator is not held to the limit: full of other peers, a node would
      -- turn away the validators it votes with, so it gets at most one slot per
      -- validator past the limit. This is decided on the key the Hello proved.
      -- Decided on the key the RLPx handshake only claimed, anyone could fill
      -- those slots by presenting validators' public keys.
      let limit = Conf.maxConnections (p2pConfig ethConf)
          isValidator = isValidatorKey validators $ pPeerPubkey peer
      when (numActivePeers > limit && not (isValidator && numActivePeers <= limit + length validators)) $ do
        yield $ Right $ Disconnect TooManyPeers
        throwIO CurrentlyTooManyPeers

      let helloMsg' =
            Hello
              { version = 4,
                clientId = "STRATO/v" ++ stratoVersion ++ "/linux/Haskell",
                capability = [ETH (fromIntegral ethVersion)],
                port = 0,
                nodeId = myPubkey
              }
      yield $ Right helloMsg'
    other -> assertHandshake other
  awaitMsgWithin handshakeWaitSeconds >>= \case
    Just Status {protocolVersion = ver, highestBlockNum = theirHighestBlockNum, genesisHash = peerGH, latestHash = peerBestHash, networkID = networkID'} -> do
      $logInfoS "serverHandshake/Status{}" "received status"
      -- starting at protocol version 63, total difficulty is exactly block number (not 8192 more)
      let highestBlockNum' = if ver < 63 then theirHighestBlockNum - 8192 else theirHighestBlockNum
      BestSequencedBlock bHash myHighestBlockNum _ _ _ <- lift $ Mod.get (Mod.Proxy @BestSequencedBlock)
      GenesisBlockHash genHash <- lift $ Mod.access (Mod.Proxy @GenesisBlockHash)
      -- Answer before judging: a peer on another network then fails its own
      -- genesis check on our Status and bans this address, where a bare close
      -- looked like a crash and was dialed again a few seconds later.
      yield $
        Right
          Status
            { protocolVersion = fromIntegral ethVersion,
              networkID = Conf.networkID (networkConfig ethConf),
              highestBlockNum = myHighestBlockNum,
              latestHash = bHash,
              genesisHash = genHash
            }
      when (peerGH /= genHash) $ do
        yield $ Right $ Disconnect OtherSubprotocolReason
        throwIO WrongGenesisBlock
      when (networkID' /= Conf.networkID (networkConfig ethConf)) $ do
        yield $ Right $ Disconnect OtherSubprotocolReason
        throwIO NetworkIDMismatch

      lift . updatePeerLastBestBlockHash peer $ PeerLastBestBlockHash peerBestHash
      lift . claimPeerBest (pPeerHost peer) $ BestBlock peerBestHash highestBlockNum'
      startSyncTask peer highestBlockNum'

      lift stampActionTimestamp
    other -> assertHandshake other
  handleEvents peer .| filterMC (either (const $ return True) checkOutbound)

-- | The peer's next message, giving up after @n@ timer ticks (a second each)
-- without one.
awaitMsgWithin :: (MonadIO m) => Int -> ConduitM Event (Either P2PCNC Message) m (Maybe Message)
awaitMsgWithin n =
  await >>= \case
    Just (MsgEvt msg) -> return (Just msg)
    Just TimerEvt
      | n <= 1        -> return Nothing
      | otherwise     -> awaitMsgWithin (n - 1)
    Nothing           -> return Nothing
    _                 -> awaitMsgWithin n

-- | How long a peer has to send each handshake message (its Hello after the
-- RLPx handshake, then its Status). Without a deadline on every one, a peer
-- that went quiet partway through held its connection, and the slot it
-- counts against, for good.
handshakeWaitSeconds :: Int
handshakeWaitSeconds = 10

-- | Take a new sync task for this peer and ask it for the task's headers, or
-- mark the task 'NotReady' when they lie beyond the peer's (version-normalized) tip.
startSyncTask ::
  MonadP2P m =>
  PPeer ->
  Integer ->
  ConduitM Event (Either P2PCNC Message) m ()
startSyncTask peer peerBest = do
  $logInfoS "serverHandshake" $ T.pack $ "Attempting to get a new sync task, highest block number is " ++ show peerBest
  BestSequencedBlock _ myBest _ _ _ <- lift $ Mod.get (Mod.Proxy @BestSequencedBlock)
  lift (getNewSyncFetch peer myBest peerBest) >>= \case
    Nothing ->
      $logInfoS "serverHandshake" $ T.pack $ "no new SyncTask available"
    Just (syncTask, fetchNumber) -> do
      $logInfoS "serverHandshake" $ T.pack $ "new SyncTask: " ++ shortDescription syncTask
      if fetchNumber <= peerBest
        then syncFetchTask syncTask fetchNumber
        else do
          $logInfoS "startSyncTask" $ T.pack $ "sync task chiliad higher than world highest block (#" ++ show peerBest ++ "), marking the new chiliad as 'NotReady'"
          lift setSyncTaskNotReady

assertHandshake ::
  (MonadLogger m, MonadIO m) =>
  Maybe Message ->
  m ()
assertHandshake mmsg = do
  let theFail = maybe PeerDisconnected (EventBeforeHandshake . shortDescription) mmsg
  $logErrorS "assertHandshake" . T.pack $ "assertHandshake called: " ++ show theFail
  throwIO theFail

cbSafeTake' ::
  forall o m.
  Monad m =>
  Int ->
  ConduitM BC.ByteString o m BC.ByteString
cbSafeTake' i = fromMaybe (error "cb\"Safe\"Take: not enough data") <$> cbSafeTake i

getRLPData :: Monad m => forall void. ConduitM B.ByteString void m B.ByteString
getRLPData =
  fromMaybe (error "no rlp data") <$> CB.head >>= \case
    x | x < 128 -> return $ B.singleton x
    x | x >= 192 && x <= 192 + 55 -> do
      rest <- cbSafeTake' $ fromIntegral $ x - 192
      return $ x `B.cons` rest
    x | x >= 0xF8 && x <= 0xFF -> do
      length' <- cbSafeTake' $ fromIntegral x - 0xF7
      -- The length is the peer's word, up to eight bytes of it: read no message
      -- larger than a peer may send.
      let size = bytes2Integer $ B.unpack length'
      when (size > toInteger maxMessageSize) . error $
        "RLP message declares " ++ show size ++ " bytes, over the " ++ show maxMessageSize ++ " byte limit"
      rest <- cbSafeTake' $ fromInteger size
      return $ x `B.cons` length' `B.append` rest
    x -> error $ "missing case in getRLPData: " ++ show x

bytesToMessages :: Monad m => ConduitM B.ByteString Message m ()
bytesToMessages = forever $ do
  msgTypeData <- cbSafeTake' 1
  let word = fromInteger (rlpDecode $ rlpDeserialize msgTypeData :: Integer)
  objBytes <- getRLPData
  unless (rlpItemsAtMost maxMessageItems objBytes) . error $
    "RLP message holds more than " ++ show maxMessageItems ++ " items"
  yield $ obj2WireMessage word $ rlpDeserialize objBytes

-- | The most RLP items one inbound message may hold. Decoding builds a heap
-- object per item, so a message of one-byte items costs many times its size in
-- memory; within maxMessageSize, real messages hold far fewer items than this.
maxMessageItems :: Int
maxMessageItems = 4000000

-- | Whether an RLP encoding holds at most @cap@ items, counted from the item
-- headers without decoding anything. A list's payload is its items laid end to
-- end, so one pass over the headers sees every item at every depth. Each item's
-- header and payload must fit inside its innermost enclosing list, as the
-- decoder parses them; one that runs past it is refused, since the decoder would
-- read it differently (narrowing an oversized length to an Int, or splitting the
-- bytes it overran into siblings this count never saw). Lists nest at most
-- maxRlpDepth deep.
rlpItemsAtMost :: Int -> B.ByteString -> Bool
rlpItemsAtMost cap bs = go 0 [B.length bs] 0
  where
    byteAt i = fromIntegral (B.index bs i) :: Integer
    lengthAt i k = foldl' (\acc j -> acc * 256 + byteAt (i + j)) 0 [0 .. k - 1]
    -- @ends@: where each enclosing payload stops, innermost first
    go :: Int -> [Int] -> Int -> Bool
    go _ [] _ = True
    go i ends@(end : outer) items
      | items > cap = False
      | i == end = go i outer items
      | otherwise =
          let b = byteAt i
           in if b < 0x80
                then go (i + 1) ends (items + 1)
                else withPayload i end b $ \start len ->
                  if b <= 0xBF
                    then go (start + len) ends (items + 1)
                    else length ends <= maxRlpDepth && go start (start + len : ends) (items + 1)
    -- the payload (start, length) of the item at @i@ with first byte @b@, if its
    -- header and payload both end by @end@
    withPayload i end b k
      | i + header > end || len < 0 || toInteger (i + header) + len > toInteger end = False
      | otherwise = k (i + header) (fromInteger len)
      where
        (base, longBase) = if b <= 0xBF then (0x80, 0xB7) else (0xC0, 0xF7)
        short = b <= longBase
        ll = fromInteger (b - longBase)
        header = if short then 1 else 1 + ll
        len
          | short = b - base
          | i + header > end = -1
          | otherwise = lengthAt (i + 1) ll

-- | How deep lists may nest in a message: real ones nest a few levels.
maxRlpDepth :: Int
maxRlpDepth = 64

-- | Whether a peer's key is a current validator's. A stored key that is no public
-- key (discovery once took any 64 bytes as a node ID) belongs to nobody, rather
-- than throwing in the conversion.
isValidatorKey :: [Validator] -> Maybe Point -> Bool
isValidatorKey validators mKey = case mKey of
  Just p@(Point _ _) | Just pub <- Secp256k1.importPublicKey (B.cons 0x04 $ pointToBytes p) -> Validator (fromPublicKey pub) `elem` validators
  _ -> False

maxMessageSize :: Int
maxMessageSize = 1 `shiftL` 24

messageToBytes :: Monad m => ConduitM Message B.ByteString m ()
messageToBytes = mapC serializeWithRespectToMaxMessageSize
  where
    serializeWithRespectToMaxMessageSize :: Message -> B.ByteString
    serializeWithRespectToMaxMessageSize msg =
      let (theWord, o) = wireMessage2Obj msg
          bs = theWord `B.cons` rlpSerialize o
       in if B.length bs >= maxMessageSize
            then case msg of
              NewBlockHashes arr -> serializeWithRespectToMaxMessageSize . NewBlockHashes $ firstHalf arr
              Transactions arr -> serializeWithRespectToMaxMessageSize . Transactions $ firstHalf arr
              BlockHeaders arr -> serializeWithRespectToMaxMessageSize . BlockHeaders $ firstHalf arr
              GetBlockBodies arr -> serializeWithRespectToMaxMessageSize . GetBlockBodies $ firstHalf arr
              BlockBodies arr -> serializeWithRespectToMaxMessageSize . BlockBodies $ firstHalf arr
              GetChainDetails arr -> serializeWithRespectToMaxMessageSize . GetChainDetails $ firstHalf arr
              ChainDetails arr -> serializeWithRespectToMaxMessageSize . ChainDetails $ firstHalf arr
              _ ->
                error $
                  printf
                    "messageToBytes: message (%s...) too large to be sent via RLPx and can't be truncated (%d >= %d)"
                    (take 50 $ show msg)
                    (B.length bs)
                    maxMessageSize
            else bs

    firstHalf :: [a] -> [a]
    firstHalf arr = take (length arr `div` 2) arr
