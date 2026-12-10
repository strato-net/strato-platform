{-# LANGUAGE EmptyDataDecls #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}

module Blockchain.Data.RawTransaction
  ( RawTransaction (..),
    insertRawTX,
    insertRawTX',
    insertStorableRawTXs,
  )
where

import BlockApps.Logging
import Blockchain.DB.SQLDB
import Blockchain.DBM
import Blockchain.Data.DataDefs
import Blockchain.Strato.Model.Keccak256 (Keccak256, keccak256ToHex)
import Control.Monad
import Control.Monad.IO.Class
import Control.Monad.IO.Unlift
import Control.Monad.Trans.Reader
import qualified Data.ByteString.Char8 as BC
import Data.Maybe (catMaybes)
import qualified Data.Text as T
import qualified Database.Persist.Postgresql as SQL
import Database.PostgreSQL.Simple (SqlError (..))
import UnliftIO.Exception

insertRawTX :: HasSQLDB m => DebugMode -> [RawTransaction] -> m ()
insertRawTX m rawTXs = sqlQuery $ insertRawTX' m rawTXs

-- | Inserts each transaction not already stored. One Postgres refuses for its
-- data is skipped and logged, and the rest still go in.
insertRawTX' ::
  MonadUnliftIO m =>
  DebugMode ->
  [RawTransaction] ->
  ReaderT (SQL.PersistEntityBackend RawTransaction) m ()
insertRawTX' mode rawTXs =
  forM_ rawTXs $ \rawTX -> do
    ret <- try . storable $ SQL.insertBy rawTX
    case ret of
      Left e -> liftIO $ (if mode == Log then putStrLn else error) $ "TX already inserted: " ++ show (e :: SomeException)
      Right (Left refusal) -> skipped rawTX refusal
      Right (Right _) -> return ()

-- | Inserts new transactions in one statement and returns their keys by hash.
-- If Postgres refuses one for its data, they go in one at a time instead, and
-- each refused one is skipped, logged and left out of the result.
insertStorableRawTXs ::
  MonadUnliftIO m =>
  [RawTransaction] ->
  SQL.SqlPersistT m [(Keccak256, SQL.Key RawTransaction)]
insertStorableRawTXs rawTXs =
  storable (SQL.insertMany rawTXs) >>= \case
    Right keys -> return $ zip (map rawTransactionTxHash rawTXs) keys
    Left _ -> fmap catMaybes . forM rawTXs $ \rawTX ->
      storable (SQL.insert rawTX) >>= \case
        Right key -> return $ Just (rawTransactionTxHash rawTX, key)
        Left refusal -> Nothing <$ skipped rawTX refusal

-- | Runs a write under a savepoint. If Postgres refuses it for its data
-- (SQLSTATE class 22, such as a number wider than its numeric column), only
-- the write is undone and the refusal returned, so the transaction around it
-- goes on. Any other failure propagates.
storable :: MonadUnliftIO m => SQL.SqlPersistT m a -> SQL.SqlPersistT m (Either SqlError a)
storable write = do
  SQL.rawExecute "SAVEPOINT storable" []
  outcome <- tryJust refusedData write
  case outcome of
    Right _ -> SQL.rawExecute "RELEASE SAVEPOINT storable" []
    Left _ -> do
      SQL.rawExecute "ROLLBACK TO SAVEPOINT storable" []
      SQL.rawExecute "RELEASE SAVEPOINT storable" []
  return outcome
  where
    refusedData e = if "22" `BC.isPrefixOf` sqlState e then Just e else Nothing

-- | Logged with the node's own logger, so callers need no logging context.
skipped :: MonadIO m => RawTransaction -> SqlError -> m ()
skipped rawTX refusal =
  liftIO . runLoggingT . $logWarnS "insertRawTX" . T.pack $
    "skipped transaction " ++ keccak256ToHex (rawTransactionTxHash rawTX)
      ++ ": Postgres cannot store it (" ++ BC.unpack (sqlErrorMsg refusal) ++ ")"
