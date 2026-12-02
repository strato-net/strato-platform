{-# LANGUAGE DataKinds            #-}
{-# LANGUAGE FlexibleContexts     #-}
{-# LANGUAGE FlexibleInstances    #-}
{-# LANGUAGE LambdaCase           #-}
{-# LANGUAGE OverloadedStrings    #-}
{-# LANGUAGE QuasiQuotes          #-}
{-# LANGUAGE ScopedTypeVariables  #-}
{-# LANGUAGE TemplateHaskell      #-}
{-# LANGUAGE UndecidableInstances #-}

module Blockchain.SyncDB
  ( HasSyncDB(..),
    SyncStatus(..),
    getBestBlockInfo,
    putBestBlockInfo,
    getBestSequencedBlockInfo,
    putBestSequencedBlockInfo,
    forceBestBlockInfo,
    commonAncestorHelper,
    getWorldBestBlockInfo,
    putWorldBestBlockInfo,
    getSyncStatus,
    getSyncStatusNow,
    getCirrusBestBlockNumber,
    updateCirrusBestBlockNumber
  )
where

import           BlockApps.Logging
import           Blockchain.BlockDB
import           Blockchain.DB.SQLDB
import           Blockchain.Model.SyncState
import           Blockchain.Model.SyncTask
import           Blockchain.Strato.Model.Host
import           Blockchain.Strato.Model.Keccak256
import           Blockchain.Strato.RedisBlockDB.Models as Models
import           Control.Concurrent                    (myThreadId, threadDelay)
import           Control.Monad
import           Control.Monad.Composable.Base         (Eff, Logger, runEff)
import           Control.Monad.Reader                  (ask)
import           Control.Monad.Trans
import qualified Data.ByteString.Char8                 as S8
import qualified Data.Text                             as T
import           Data.Time
import qualified Data.UUID                             as UUID
import qualified Data.UUID.V4                          as UUID
import           System.IO.Unsafe                      (unsafePerformIO)
import           Database.Esqueleto.Legacy
import           Data.Int                              (Int64)
import qualified Database.Persist.Sql                  as SQL
import           Database.Persist.SqlBackend           (getRDBMS)
import           Database.Redis                        (Redis, RedisCtx)
import qualified Database.Redis                        as REDIS
import qualified Text.Colors                           as CL
import           Text.Format
import           Text.RawString.QQ

newtype SyncStatus = SyncStatus { unSyncStatus :: Bool }

liftLog :: MonadIO m => Eff '[Logger] a -> m a
liftLog = liftIO . runEff . runLogging

bestBlockInfoKey :: S8.ByteString
bestBlockInfoKey = S8.pack "<best>"
{-# INLINE bestBlockInfoKey #-}

bestSequencedBlockInfoKey :: S8.ByteString
bestSequencedBlockInfoKey = S8.pack "<best_sequenced>"
{-# INLINE bestSequencedBlockInfoKey #-}

putBestBlockInfo ::
  Keccak256 ->
  Integer ->
  Redis (Either REDIS.Reply REDIS.Status)
putBestBlockInfo newSha newNumber = do
  result <- forceBestBlockInfo newSha newNumber
  checkAndUpdateSyncStatus
  return result

-- | Used to seed the first bestBlock, e.g. genesis block in strato-setup
forceBestBlockInfo :: RedisCtx m f => Keccak256 -> Integer -> m (f REDIS.Status)
forceBestBlockInfo sha i =
  forceBestBlockInfo' bestBlockInfoKey (BestBlock sha i) --`totalRecall` (,,)

forceBestBlockInfo' :: RedisCtx m f => S8.ByteString -> BestBlock -> m (f REDIS.Status)
forceBestBlockInfo' key = REDIS.set key . toValue

-- | Redis answers almost every command with @-LOADING@ while it reads its
-- dump back into memory after a restart; on a node with a multi-GB dataset
-- that window is tens of seconds. It is a transient startup state, not a
-- failure, so wait it out rather than propagating it: convoke kills every
-- other process when any single one exits, so failing here turns a slow Redis
-- start into a full node outage that needs manual recovery.
redisLoadingBackoff :: Int
redisLoadingBackoff = 2 {- s -} * 1000000 {- us/s -}

maxRedisLoadingRetries :: Int
maxRedisLoadingRetries = 150 -- ~5 minutes at redisLoadingBackoff

isLoadingReply :: REDIS.Reply -> Bool
isLoadingReply (REDIS.Error e) = "LOADING" `S8.isPrefixOf` e
isLoadingReply _               = False

-- | Retry for as long as Redis reports it is still loading its dataset. Every
-- other reply, errors included, is handed back untouched.
retryWhileRedisLoading :: T.Text -> Redis (Either REDIS.Reply a) -> Redis (Either REDIS.Reply a)
retryWhileRedisLoading src act = withRetryCount 0
  where
    withRetryCount theRetryCount = act >>= \case
      Left err | isLoadingReply err && theRetryCount < maxRedisLoadingRetries -> do
        when (theRetryCount `mod` 5 == 0) . liftLog $
          $logWarnS src . T.pack $
            "Redis is still loading its dataset, waiting (attempt "
              ++ show (theRetryCount + 1) ++ "/" ++ show maxRedisLoadingRetries ++ ")"
        liftIO $ threadDelay redisLoadingBackoff
        withRetryCount (theRetryCount + 1)
      res -> return res

getBestBlockInfo :: Redis (Maybe BestBlock)
getBestBlockInfo = getBestBlockInfo' bestBlockInfoKey

getBestSequencedBlockInfo :: Redis (Maybe BestSequencedBlock)
getBestSequencedBlockInfo =
  retryWhileRedisLoading "getBestSequencedBlockInfo" (REDIS.get bestSequencedBlockInfoKey) >>= \case
    Left e  -> error $ "error trying to get BestSequencedBlock: " ++ show e
    Right v ->  return $ fmap fromValue v

putBestSequencedBlockInfo :: RedisCtx m f => BestSequencedBlock -> m (f REDIS.Status)
putBestSequencedBlockInfo = REDIS.set bestSequencedBlockInfoKey . toValue

getBestBlockInfo' :: S8.ByteString -> Redis (Maybe BestBlock)
getBestBlockInfo' key =
  retryWhileRedisLoading "getBestBlockInfo'" (REDIS.get key) >>= \case
    Left x -> do
      liftLog $ $logErrorS "getBestBlockInfo'" . T.pack $ "got Left " ++ show x
      return Nothing
    Right v -> case v of
      Nothing -> return Nothing -- return . Left $ REDIS.SingleLine "No BestBlock data set in RedisBlockDB"
      Just bs -> return . Just $ BestBlock sha num
        where
          BestBlock sha num = fromValue bs

worldBestBlockKey :: S8.ByteString
worldBestBlockKey = "<worldbest>"
{-# INLINE worldBestBlockKey #-}

getWorldBestBlockInfo :: Redis (Maybe BestBlock)
getWorldBestBlockInfo = getBestBlockInfo' worldBestBlockKey

-- | Record the best block the connected peers agree on. Unlike the node's own best
-- block this is not a high-water mark: p2p recomputes it from the peers' current
-- claims, so it also comes down when a peer that overstated its height is outvoted
-- or disconnects.
putWorldBestBlockInfo :: BestBlock -> Redis ()
putWorldBestBlockInfo best = do
  forceBestBlockInfo' worldBestBlockKey best >>= \case
    Right _ -> pure ()
    Left err -> error $ "Failed to update world best block in Redis: " ++ show err
  checkAndUpdateSyncStatus

-- Put this after any "best block" or "world best block" update.
-- We can't put this in the update functions themselves since multiExec fudges things up
checkAndUpdateSyncStatus :: Redis ()
checkAndUpdateSyncStatus = do
  status <- getSyncStatus
  nodeBestBlock <- getBestBlockInfo
  worldBestBlock <- getWorldBestBlockInfo
  let nodeNumber = bestBlockNumber <$> nodeBestBlock
      worldNumber = bestBlockNumber <$> worldBestBlock

  case (status, nodeNumber, worldNumber) of
    (Just False, Just ntd, Just wtd) -> when (ntd >= wtd) (void $ putSyncStatus True)
    (Just True, Just ntd, Just wtd) -> when (ntd + 1 < wtd) (void $ putSyncStatus False) -- only putSyncStatus false if the node is actually falling behind
    (Nothing, Just ntd, Just wtd) -> void $ putSyncStatus (ntd >= wtd)
    (Nothing, Nothing, Just _) -> void $ putSyncStatus False
    (_, Just _, Nothing) -> void $ putSyncStatus True
    _ -> pure ()

getSyncStatusNow :: Redis (Maybe Bool)
getSyncStatusNow = do
  status <- getSyncStatus
  if case status of Just True -> True; _ -> False
    then pure $ Just True
    else do
      nodeBestBlock <- getBestBlockInfo
      worldBestBlock <- getWorldBestBlockInfo
      let nodeNumber = bestBlockNumber <$> nodeBestBlock
          worldNumber = bestBlockNumber <$> worldBestBlock
      pure $
        Just $ case (status, nodeNumber, worldNumber) of
          (Just False, Just ntd, Just wtd) -> ntd >= wtd
          (Nothing, Just ntd, Just wtd)    -> ntd >= wtd
          (Nothing, Nothing, Just _)       -> False
          _                                -> False

syncStatusKey :: S8.ByteString
syncStatusKey = "<sync_status>"
{-# INLINE syncStatusKey #-}

cirrusBestBlockNumberKey :: S8.ByteString
cirrusBestBlockNumberKey = "<cirrus_best>"
{-# INLINE cirrusBestBlockNumberKey #-}

-- | Highest block number slipstream has finished indexing into Cirrus.
-- Written by slipstream after each fully-processed vmevents batch; folded into
-- the metadata isSynced flag so it does not flip true while Cirrus is still
-- catching up on the vmevents backlog.
getCirrusBestBlockNumber :: Redis (Maybe Integer)
getCirrusBestBlockNumber = fmap fromValue . eitherToMaybe <$> REDIS.get cirrusBestBlockNumberKey
  where
    eitherToMaybe :: Either a (Maybe b) -> Maybe b
    eitherToMaybe (Left _)  = Nothing
    eitherToMaybe (Right a) = a

-- | Monotonic: keeps the stored high-water mark even if a caller reports an
-- older block (e.g. a replayed batch after a consumer rebalance).
updateCirrusBestBlockNumber :: Integer -> Redis ()
updateCirrusBestBlockNumber n = do
  current <- getCirrusBestBlockNumber
  when (maybe True (< n) current) . void $ REDIS.set cirrusBestBlockNumberKey (toValue n)

getSyncStatus :: Redis (Maybe Bool)
getSyncStatus = fmap fromValue . eitherToMaybe <$> REDIS.get syncStatusKey
  where
    eitherToMaybe :: Either a (Maybe b) -> Maybe b
    eitherToMaybe (Left _)  = Nothing
    eitherToMaybe (Right a) = a

putSyncStatus :: RedisCtx m f => Bool -> m (f REDIS.Status)
putSyncStatus status = REDIS.set syncStatusKey $ toValue status

class HasSyncDB m where
  clearAllSyncTasks :: m ()
  getCurrentSyncTask :: m (Maybe SyncTask)
  getNewSyncTask :: Host -> Integer -> m (Maybe SyncTask)
  setSyncTaskFinished :: SyncTask -> m ()
  setSyncTaskNotReady :: m ()
  reopenSyncTask :: Integer -> m ()

-- Each handler has its own thread; the process namespace prevents ID reuse
-- after a restart, without passing a connection ID through the P2P monad.
{-# NOINLINE syncProcessId #-}
syncProcessId :: UUID.UUID
syncProcessId = unsafePerformIO UUID.nextRandom

syncConnectionId :: IO T.Text
syncConnectionId = do
  thread <- myThreadId
  return $ UUID.toText syncProcessId <> ":" <> T.pack (show thread)

-- Sync tasks live in the peer store, which on a cell is not the eth
-- database (see "Blockchain.DBM").
instance HasPeerStore m => HasSyncDB m where
  clearAllSyncTasks = peerQuery $ do
    connectionId <- liftIO syncConnectionId
    rawExecute
        [r|
            UPDATE "sync_task"
            SET "connection_id" = NULL
            WHERE "connection_id" = ?
        |]
        [toPersistValue connectionId]

  getCurrentSyncTask = peerQuery $ do
    connectionId <- liftIO syncConnectionId
    vals <-
        select $ from $ \syncTask -> do
          where_ (
            (syncTask^.SyncTaskConnectionId ==. val (Just connectionId))
            &&.
            (syncTask ^. SyncTaskStatus ==. val Assigned)
            )
          return syncTask

    -- This function shouldn't be called unless we have a current task assigned....
    -- A connected peer could still trigger it even if none assigned (ie- by sending an unrequested BlockBody message),
    -- however, this is bad behavior and it is good and right that we throw an erro and hang up on that peer
    -- (hence, "error" is the correct response below).
    case vals of
      [v] -> return $ Just $ SQL.entityVal v
      [] -> return Nothing
      _ -> error $ CL.red $ "multiple sync tasks found in call to getCurrentSyncTask:\n" ++ unlines (map (format . entityVal) vals)

  getNewSyncTask "127.0.0.1" _ = return Nothing -- empirically, I've observed a lot of wasted time trying to sync from the loopback....  Probably should just stop self-connect from even happening, but for now I'll just filter it out here
  getNewSyncTask host highestBlockNum = peerQuery $ do
    connectionId <- liftIO syncConnectionId
    now <- liftIO getCurrentTime
    let oneMinuteAgo = addUTCTime (-60) now
        -- An integer: Integer persists as text, and SQLite orders every
        -- integer below every text value, so the bound never held there.
        -- Clamped to 0..maxBound first, so the conversion cannot wrap.
        chiliadLimit = SQL.PersistInt64 . fromInteger . max 0 . min (toInteger (maxBound :: Int64)) $ 1 + highestBlockNum `div` 1000
    rdbms <- getRDBMS <$> ask

    -- The SQLite peer store has no row locks (a writer holds the whole file
    -- for its transaction, which serialises the two processes as FOR UPDATE
    -- SKIP LOCKED does on Postgres), no sequences (the insert numbers the
    -- new chiliad from the highest one present, which is what the chiliad
    -- sequence yields on a table that only ever grows) and no now().
    result <- if rdbms == "sqlite"
      then rawSql
        [r|
            UPDATE "sync_task"
            SET "host" = ?, "assignment_time" = ?, "status" = 'Assigned', "connection_id" = ?
            WHERE "id" = (
                SELECT "id"
                FROM "sync_task"
                WHERE "assignment_time" < ?
                  AND "status" != 'Finished'
                ORDER BY "assignment_time" ASC
                LIMIT 1
            )
            RETURNING ??
        |]
        [toPersistValue host, toPersistValue now, toPersistValue connectionId, toPersistValue oneMinuteAgo]
      else rawSql
        [r|
            UPDATE "sync_task"
            SET "host" = ?, "assignment_time" = ?, "status" = 'Assigned', "connection_id" = ?
            WHERE "id" = (
                SELECT "id"
                FROM "sync_task"
                WHERE "assignment_time" < ?
                  AND "status" != 'Finished'
                ORDER BY "assignment_time" ASC
                LIMIT 1
                FOR UPDATE SKIP LOCKED
            )
            RETURNING ??
        |]
        [toPersistValue host, toPersistValue now, toPersistValue connectionId, toPersistValue oneMinuteAgo]

    case result of
      oneTask:_ -> return $ Just $ entityVal oneTask
      [] -> do
        -- No existing task, make a new one, unless the chiliad it would get
        -- lies beyond the peer's tip. The bound is the chiliad about to be
        -- allocated (MAX + 1 on SQLite, the sequence's next value on
        -- Postgres), not the row count: a task table seeded at the chiliad of
        -- the Redis best block (see strato-p2p's initConfig) is sparse, and a
        -- row count would let tasks past the tip through.
        results <- if rdbms == "sqlite"
          then SQL.rawSql
            [r|
              INSERT INTO "sync_task" ("chiliad", "assignment_time", "host", "status", "connection_id")
              SELECT (SELECT COALESCE(MAX("chiliad") + 1, 0) FROM "sync_task"), ?, ?, 'Assigned', ?
              WHERE (SELECT COALESCE(MAX("chiliad") + 1, 0) FROM "sync_task") < ?
              RETURNING ??
            |] [toPersistValue now, toPersistValue host, toPersistValue connectionId, chiliadLimit]
          else SQL.rawSql
            [r|
              INSERT INTO sync_task (host, connection_id)
              SELECT ?, ?
              WHERE (SELECT CASE WHEN is_called THEN last_value + 1 ELSE last_value END FROM chiliad) < ?
              RETURNING ??
            |] [toPersistValue host, toPersistValue connectionId, chiliadLimit]

        case results of
          [v] -> return $ Just $ SQL.entityVal v
          []  -> return Nothing
          _   -> error "this seems impossible, getNewSyncTask tried to create one new task, but multiple were created.  Internal error"

  setSyncTaskFinished task = peerQuery $ do
    connectionId <- liftIO syncConnectionId
    update $ \syncTask -> do
      set syncTask [SyncTaskStatus =. val Finished]
      where_ (
        (syncTask^.SyncTaskConnectionId ==. val (Just connectionId))
        &&.
        (syncTask^.SyncTaskHost ==. val (syncTaskHost task))
        &&.
        (syncTask^.SyncTaskChiliad ==. val (syncTaskChiliad task))
        &&.
        (syncTask^.SyncTaskStatus ==. val Assigned)
        )
    return ()

  setSyncTaskNotReady = peerQuery $ do
    connectionId <- liftIO syncConnectionId
    update $ \syncTask -> do
      set syncTask [SyncTaskStatus =. val NotReady]
      where_ (
        (syncTask^.SyncTaskConnectionId ==. val (Just connectionId))
        &&.
        (syncTask^.SyncTaskStatus ==. val Assigned)
        )
    return ()

  -- A chiliad is marked finished once its bodies are downloaded, not once
  -- they are sequenced, so a block the sequencer drops (e.g. one on the
  -- malformed-block blacklist) leaves a finished chiliad nothing will ever
  -- fetch again. Make it assignable, with the epoch as its assignment time so
  -- 'getNewSyncTask' hands it out before anything else.
  reopenSyncTask chiliad = peerQuery $ do
    update $ \syncTask -> do
      set syncTask
        [ SyncTaskStatus =. val NotReady,
          SyncTaskAssignmentTime =. val (UTCTime (fromGregorian 1970 1 1) 0),
          SyncTaskConnectionId =. val Nothing
        ]
      where_ (
        (syncTask^.SyncTaskChiliad ==. val (fromIntegral chiliad))
        &&.
        (syncTask^.SyncTaskStatus ==. val Finished)
        )
    return ()
