{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TupleSections #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE MonoLocalBinds  #-}
{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE DataKinds #-}

{-# OPTIONS -fno-warn-deprecations #-}

module Blockchain.Slipstream.OutputData (
  SqlType(..),
  TableConstraint(..),
  OnConflict(..),
  SlipstreamQuery(..),
  slipstreamQueryPostgres,
  batchStateQueries,
  stateKind,
  slipstreamQueryText,
  dedupC,
  ProcessedCollectionRow(..),
  pipeInsertGlobalEventTable,
  insertGlobalEventTableQuery,
  codeTableName,
  insertIndexTable,
  insertDelegatecall,
  insertCollectionTable,
  refreshMaterializedView,
  createFkeyFunctions,
  insertInheritance,
  createIndexTable,
  createCollectionTable,
  createExpandEventTables,
  notifyPostgREST,
  aggEventToCollectionRows,
  valueToSQLText',
  initialSlipstreamQueries
  ) where


import           BlockApps.Solidity.Value as V
import qualified BlockApps.SolidVMStorageDecoder as SolidVM
import           Conduit
import           Control.Lens ((^.))
import           Control.Monad
import qualified Data.Aeson                      as Aeson
import           Data.Bool                       (bool)
import qualified Data.Set as Set
import qualified Data.ByteString as BS
import qualified Data.ByteString.Base16         as Base16
import qualified Data.ByteString.Lazy            as BL
import           Data.Map                        (Map)
import qualified Data.Map.Strict                 as Map
import           Data.Maybe                      (catMaybes, fromMaybe, listToMaybe, mapMaybe)
import           Data.Text                       (Text)
import qualified Data.Text                       as T
import           Bloc.Server.Utils               (partitionWith)
import           BlockApps.Logging
import           Blockchain.Slipstream.Data.Action
import qualified Blockchain.Slipstream.Events               as E
import           Blockchain.Slipstream.QueryFormatHelper
import           Blockchain.Slipstream.SolidityValue
import           Blockchain.Strato.Model.Address
import qualified SolidVM.Model.Event   as Action
import           Blockchain.Strato.Model.Keccak256
import           Blockchain.Stream.Action        (Delegatecall(..))
import           Data.Text.Encoding              (decodeUtf8, decodeUtf8')
import           Data.Time
import           SolidVM.Model.CodeCollection    hiding (Contract, contractName, contracts, parents)
import qualified SolidVM.Model.CodeCollection.VarDef as VarDef
import           SolidVM.Model.SolidString
import           SolidVM.Model.Storable
import qualified SolidVM.Model.Type              as SVMType
import qualified SolidVM.Model.Value             as SVMValue
import           Text.Printf
import qualified Data.Text.Encoding as TE

newtype First b a = First {unFirst :: (a, b)}

instance Functor (First b) where
  fmap f (First (a, b)) = First (f a, b)

data ForeignKeyInfo = ForeignKeyInfo
  { fkiFunctionName    :: Text
  , fkiSourceTableName :: TableName
  , fkiDestTableName   :: TableName
  , fkiOneToMany       :: Bool
  , fkiColumnName      :: Text
  , fkiColumnType      :: SqlType
  }
  deriving (Eq, Ord, Show)

data TableConstraint = Unique Text Text
                     | Foreign Text [Text] TableName [Text]
                     deriving (Eq, Ord, Show)

data OnConflict = DoNothing
                | OnConflict
  { conflictCols       :: [Text]
  , conflictUpdateCols :: [Text]
  , extraSQL           :: Maybe Text
  , conflictWhere      :: Maybe Text
  } deriving (Eq, Ord, Show)

data SlipstreamQuery = CreateTable
                        { tableName :: TableName
                        , tableColumns :: TableColumns
                        , primaryKeyColumns :: [Text]
                        , tableConstraint :: Maybe TableConstraint
                        , tableIndexes :: [(Text, [Text])]
                        }
                     | CreateView
                        { viewName :: TableName
                        , sourceTableName :: TableName
                        , sourceTableColumns :: [Text]
                        , contractTableColumns :: [Text]
                        , codeTableColumns :: [Text]
                        , viewColumns :: [(TableColumns, Text)]
                        , jsonbColumns :: [(TableColumns, Text)]
                        , primaryKeyColumns :: [Text]
                        , extraJoinColumns :: [([Either Text Text], Maybe Text, Text)]
                        , groupByClause :: Maybe [Text]
                        }
                     | InsertTable
                        { tableName :: TableName
                        , tableColumns :: TableColumns
                        , values :: [[Maybe Value]]
                        , onConflict :: Maybe OnConflict
                        }
                     | InsertDelegatecall Delegatecall
                     | CreateFkeyFunction ForeignKeyInfo
                     | RefreshMaterializedView TableName
                     | NotifyPostgREST
                     | RawSQL Text
                     deriving (Eq, Ord, Show)

slipstreamQueryPostgres :: SlipstreamQuery -> Text
slipstreamQueryPostgres = slipstreamQueryText sqlTypePostgres

slipstreamQueryText :: (SqlType -> Text) -> SlipstreamQuery -> Text
slipstreamQueryText sqlTypeText CreateTable{..} = T.concat $
  [ "CREATE TABLE IF NOT EXISTS "
  , tableNameToDoubleQuoteText tableName
  , " ("
  , csv $ (\(c,t) -> wrapEscapeDouble c <> " " <> sqlTypeText t
                   <> case t of SqlSerial -> " NOT NULL"; _ -> "") <$> tableColumns
  , case primaryKeyColumns of
      [] -> ""
      _ -> ",\n  PRIMARY KEY " <> wrapAndEscapeDouble primaryKeyColumns
  , case tableConstraint of
      Nothing -> ""
      Just (Unique n uc) -> T.concat
        [ ", CONSTRAINT "
        , wrapEscapeDouble n
        , " UNIQUE "
        , uc
        ]
      Just (Foreign n lCols ftName fCols) -> T.concat
        [ ", CONSTRAINT "
        , wrapEscapeDouble n
        , " FOREIGN KEY "
        , wrapAndEscapeDouble lCols
        , " REFERENCES "
        , tableNameToDoubleQuoteText ftName
        , " "
        , wrapAndEscapeDouble fCols
        ]
  , ");\n"
  , T.concat $ (\(indexName, indexCols) -> T.concat
      [ "CREATE INDEX IF NOT EXISTS "
      , wrapEscapeDouble indexName
      , " ON "
      , tableNameToDoubleQuoteText tableName
      , wrapAndEscapeDouble indexCols
      , ";\n"
      ]
    ) <$> tableIndexes
  ] ++ (case tableName of
    HistoryTableName c n@"storage" ->
      let normalTableName = indexTableName c n
          triggerFunctionName = "\"" <> "insert_or_update_" <> tableNameToText normalTableName <> "_history_table" <> "\""
       in [ "\n\n",
            -- Create or replace the function for handling insert and update triggers
            "CREATE OR REPLACE FUNCTION ", triggerFunctionName, "() RETURNS TRIGGER AS $$\n",
            "BEGIN\n",
            "  UPDATE ",
            tableNameToDoubleQuoteText tableName <> " h\n",
            "  SET valid_to = CAST(NEW.block_timestamp AS timestamp)\n",
            "  WHERE h.address = NEW.address\n",
            "    AND h.valid_to = 'infinity'::timestamp;\n",
            "    IF TG_OP = 'INSERT' THEN\n",
            "        INSERT INTO ",
            tableNameToDoubleQuoteText tableName,
            "  SELECT NEW.*,\n",
            "         CAST(NEW.block_timestamp AS timestamp),\n",
            "         'infinity'::timestamp;\n",
            "    ELSIF TG_OP = 'UPDATE' THEN\n",
            "        INSERT INTO ",
            tableNameToDoubleQuoteText tableName,
            "  SELECT NEW.*,\n",
            "         CAST(NEW.block_timestamp AS timestamp),\n",
            "         'infinity'::timestamp;\n",
            "    END IF;\n",
            "    RETURN NEW;\n",
            "END;\n",
            "$$ LANGUAGE plpgsql;\n\n",
            -- Create trigger for insert operations
            "CREATE OR REPLACE TRIGGER \"after_insert_on_",
            tableNameToText normalTableName, "\"",
            "\nAFTER INSERT ON ",
            tableNameToDoubleQuoteText normalTableName,
            "\nFOR EACH ROW EXECUTE PROCEDURE ", triggerFunctionName, "();\n\n",
            -- Create trigger for update operations
            "CREATE OR REPLACE TRIGGER \"after_update_on_",
            tableNameToText normalTableName, "\"",
            "\nAFTER UPDATE ON ",
            tableNameToDoubleQuoteText normalTableName,
            "\nFOR EACH ROW EXECUTE PROCEDURE ", triggerFunctionName, "();"
          ]
    HistoryTableName c n@"mapping" ->
      let normalTableName = indexTableName c n
          triggerFunctionName = "\"" <> "insert_or_update_" <> tableNameToText normalTableName <> "_history_table" <> "\""
       in [ "\n\n",
            -- Create or replace the function for handling insert and update triggers
            "CREATE OR REPLACE FUNCTION ", triggerFunctionName, "() RETURNS TRIGGER AS $$\n",
            "BEGIN\n",
            "  UPDATE ",
            tableNameToDoubleQuoteText tableName <> " h\n",
            "  SET valid_to = CAST(NEW.block_timestamp AS timestamp)\n",
            "  WHERE h.address = NEW.address\n",
            "    AND h.path = NEW.path\n",
            "    AND h.valid_to = 'infinity'::timestamp;\n",
            "    IF TG_OP = 'INSERT' THEN\n",
            "        INSERT INTO ",
            tableNameToDoubleQuoteText tableName,
            "  SELECT NEW.*,\n",
            "         CAST(NEW.block_timestamp AS timestamp),\n",
            "         'infinity'::timestamp;\n",
            "    ELSIF TG_OP = 'UPDATE' THEN\n",
            "        INSERT INTO ",
            tableNameToDoubleQuoteText tableName,
            "  SELECT NEW.*,\n",
            "         CAST(NEW.block_timestamp AS timestamp),\n",
            "         'infinity'::timestamp;\n",
            "    END IF;\n",
            "    RETURN NEW;\n",
            "END;\n",
            "$$ LANGUAGE plpgsql;\n\n",
            -- Create trigger for insert operations
            "CREATE OR REPLACE TRIGGER \"after_insert_on_",
            tableNameToText normalTableName, "\"",
            "\nAFTER INSERT ON ",
            tableNameToDoubleQuoteText normalTableName,
            "\nFOR EACH ROW EXECUTE PROCEDURE ", triggerFunctionName, "();\n\n",
            -- Create trigger for update operations
            "CREATE OR REPLACE TRIGGER \"after_update_on_",
            tableNameToText normalTableName, "\"",
            "\nAFTER UPDATE ON ",
            tableNameToDoubleQuoteText normalTableName,
            "\nFOR EACH ROW EXECUTE PROCEDURE ", triggerFunctionName, "();"
          ]
    _ -> [])
slipstreamQueryText _ CreateView{..} =
  let baseColumnSet = Set.fromList $ sourceTableColumns ++ contractTableColumns ++ codeTableColumns
      sqlName = wrapEscapeDouble
      sqlLiteral = wrapEscapeSingleQ
      mappingKeyCount = length . concatMap fst $ filter ((== "key") . snd) viewColumns
      mappingKeyName i = if i == 1 then "key" else "key" <> T.pack (show (i :: Int))
      -- Array fields of struct values are stored as separate rows in the source
      -- (mapping) table: one row per element, keyed by the parent's keys plus the
      -- field name and the element index; the parent row only holds a scalar
      -- placeholder. Reassemble the array with a correlated subquery. Rows written
      -- by the old decoder stored the whole array inline as an indexed object, so
      -- fall back to jsonb_obj_to_array for those.
      arrayFieldColumn dataColumn c =
        let fieldKey = mappingKeyName (mappingKeyCount + 1)
            idxKey = mappingKeyName (mappingKeyCount + 2)
            deeperKey = mappingKeyName (mappingKeyCount + 3)
         in T.concat $
              [ "CASE WHEN jsonb_typeof(s."
              , wrapEscapeDouble dataColumn
              , "->"
              , sqlLiteral c
              , ") = 'object' THEN jsonb_obj_to_array(s."
              , wrapEscapeDouble dataColumn
              , "->"
              , sqlLiteral c
              , ") ELSE COALESCE((SELECT jsonb_agg(e.\"value\" ORDER BY (e.\"key\"->>"
              , sqlLiteral idxKey
              , ")::numeric) FROM "
              , tableNameToDoubleQuoteText sourceTableName
              , " e WHERE e.address = s.address AND e.collection_name = s.collection_name"
              ]
           ++ [ T.concat [" AND e.\"key\"->>", sqlLiteral (k <> "_hex"), " = s.\"key\"->>", sqlLiteral (k <> "_hex")]
              | k <- mappingKeyName <$> [1 .. mappingKeyCount]
              ]
           ++ [ " AND e.\"key\"->>"
              , sqlLiteral fieldKey
              , " = "
              , sqlLiteral c
              , " AND jsonb_exists(e.\"key\", "
              , sqlLiteral idxKey
              , ") AND NOT jsonb_exists(e.\"key\", "
              , sqlLiteral deeperKey
              , ")), '[]'::jsonb) END"
              ]
      -- The view is handed to slipstream_upsert_view rather than dropped and
      -- recreated here: DROP VIEW ... CASCADE takes every fkey function touching
      -- the view with it, including those owned by contracts that are not part of
      -- this code collection and so would never be recreated (#5665).
      upsertView body = T.concat
        [ "CALL slipstream_upsert_view("
        , sqlLiteral $ tableNameToTextPostgres viewName
        , ", "
        , dollarQuote body
        , ");\n"
        ]
   in upsertView . T.concat $
        [ "SELECT "
        , T.intercalate ", " $
            (("s." <>) . sqlName <$> sourceTableColumns)
         ++ (("x." <>) . sqlName <$> codeTableColumns)
         ++ (("c." <>) . sqlName <$> contractTableColumns)
         ++ concatMap (\(cols', dataColumn) -> (\(c, t) -> T.concat
            [ "CASE WHEN jsonb_exists(s."
            , wrapEscapeDouble dataColumn
            , ", "
            , sqlLiteral c
            , ") "
            , case t of
                SqlDecimal -> T.concat
                  [ "AND (s."
                  , wrapEscapeDouble dataColumn
                  , "->>"
                  , sqlLiteral c
                  , ") ~ '^\\s*-{0,1}\\d+(\\.\\d*){0,1}\\s*$' "
                  ]
                SqlBool -> T.concat
                  [ "AND jsonb_typeof(s."
                  , wrapEscapeDouble dataColumn
                  , "->"
                  , sqlLiteral c
                  , ") = 'string' "
                  ]
                _ -> ""
            , case t of
                SqlBytesKey -> T.concat
                  [ "THEN s.", wrapEscapeDouble dataColumn, "->>", sqlLiteral (c <> "_hex"), " ELSE NULL::text" ]
                SqlJsonbArray -> T.concat
                  [ "THEN jsonb_obj_to_array(s."
                  , wrapEscapeDouble dataColumn
                  , "->"
                  , sqlLiteral c
                  , ")"
                  , " ELSE '[]'::jsonb"
                  ]
                SqlJsonb -> T.concat
                  [ "THEN (s."
                  , wrapEscapeDouble dataColumn
                  , "->"
                  , sqlLiteral c
                  , ")"
                  , " ELSE to_jsonb(''::text)"
                  ]
                _ -> T.concat
                  [ "THEN (s."
                  , wrapEscapeDouble dataColumn
                  , "->>"
                  , sqlLiteral c
                  , ")"
                  , case t of
                      SqlDecimal -> "::numeric"
                      SqlBool -> " = 'true'"
                      _ -> ""
                  , " ELSE "
                  , case t of
                      SqlBool      -> "false::boolean"
                      SqlDecimal   -> "0::numeric"
                      SqlText      -> "''::text"
                      SqlTimestamp -> "'infinity'::timestamp)"
                      SqlSerial    -> "0::numeric"
                  ]
            , " END AS "
            , wrapEscapeDouble $ if c `Set.member` baseColumnSet then "arg_" <> c else c
            ]) <$> cols') viewColumns
         ++ ((\(cols', dataColumn) ->
            (<> T.concat [") AS ", wrapEscapeDouble dataColumn])
            . ("jsonb_build_object(" <>)
            . T.intercalate ", " $ concatMap (\(c, t) ->
            [ sqlLiteral $ if c `Set.member` baseColumnSet then "arg_" <> c else c
            , case t of
                SqlJsonbArray -> arrayFieldColumn dataColumn c
                _ -> T.concat
                  [ "to_jsonb(CASE WHEN jsonb_exists(s."
                  , wrapEscapeDouble dataColumn
                  , ", "
                  , sqlLiteral c
                  , ") "
                  , case t of
                      SqlJsonb -> T.concat
                        [ "THEN (s."
                        , wrapEscapeDouble dataColumn
                        , "->"
                        , sqlLiteral c
                        , ")"
                        ]
                      _ -> T.concat
                        [ "THEN (s."
                        , wrapEscapeDouble dataColumn
                        , "->>"
                        , sqlLiteral c
                        , ")"
                        ]
                  , case t of
                      SqlBool -> "::text = 'true'"
                      _ -> ""
                  , " ELSE "
                  , case t of
                      SqlBool      -> "false::boolean"
                      SqlDecimal   -> "'0'::text"
                      SqlText      -> "''::text"
                      SqlBytesKey  -> "NULL::text"
                      SqlJsonb     -> "to_jsonb(''::text)"
                      SqlTimestamp -> "'infinity'::timestamp)"
                      SqlSerial    -> "0::numeric"
                  , " END)"
                  ]
            ]) cols') <$> jsonbColumns)
        , " FROM "
        , tableNameToDoubleQuoteText sourceTableName
        , " s INNER JOIN "
        , tableNameToDoubleQuoteText contractTableName
        , " c ON s.address = c.address INNER JOIN "
        , tableNameToDoubleQuoteText codeTableName
        , " x ON c.code_hash = x.code_hash WHERE x.creator = "
        , sqlLiteral $ tableNameCreator viewName
        -- Derived contracts are looked up in the inheritance table rather than
        -- listed here, so that registering a code collection holding only some of
        -- a contract's children cannot shrink the view (#5665). The ARRAY subquery
        -- is an uncorrelated InitPlan, evaluated once per query.
        , " AND c.contract_name = ANY (ARRAY(SELECT i.child FROM "
        , tableNameToDoubleQuoteText inheritanceTableName
        , " i WHERE i.creator = "
        , sqlLiteral $ tableNameCreator viewName
        , " AND i.parent = "
        , sqlLiteral $ tableNameContractName viewName
        , ") || "
        , sqlLiteral $ tableNameContractName viewName
        , "::text)"
        , T.concat $ (\(cols, mOp, val) -> T.concat
            [ " AND "
            , T.concat $ (\case
                Right col -> "s." <> wrapEscapeDouble col
                Left raw -> raw
              ) <$> cols
            , " "
            , fromMaybe "=" mOp
            , " "
            , val
            ]
          ) <$> extraJoinColumns
        , maybe "" ((" GROUP BY " <>) . T.intercalate ", ") groupByClause
        -- , " WITH NO DATA;\n"
        -- , "CREATE UNIQUE INDEX \""
        -- , T.pack
        --     . take 32 . BC.unpack
        --     . Base16.encode . keccak256ToByteString
        --     . hash . encodeUtf8
        --     $ tableNameToText viewName
        -- , "_index\"\n  ON "
        -- , tableNameToDoubleQuoteText viewName
        -- , wrapAndEscapeDouble primaryKeyColumns
        -- , ";\n"
        -- , "COMMIT;\n"
        -- , "REFRESH MATERIALIZED VIEW "
        -- , tableNameToDoubleQuoteText viewName
        -- , ";"
        ]
slipstreamQueryText _ InsertTable{..} = T.concat $
  [ "INSERT INTO ",
    tableNameToDoubleQuoteText tableName,
    " ",
    wrapAndEscapeDouble $ fst <$> tableColumns,
    "\n  VALUES ",
    csv $ wrapParens . csv . map
      (\((_,t),v) -> fromMaybe "NULL" $ valueToSQLText t =<< v)
      . zip tableColumns
      <$> values
  ] ++ (case onConflict of
    Nothing -> []
    Just DoNothing -> ["\n ON CONFLICT DO NOTHING;"]
    Just (OnConflict conflictCols conflictUpdateCols mExtraSQL mWhere) ->
      [ "\n ON CONFLICT ",
        wrapAndEscapeDouble conflictCols,
        " DO UPDATE SET ",
        tableUpsert conflictUpdateCols,
        maybe "" (", " <>) mExtraSQL,
        maybe "" (" WHERE " <>) mWhere,
        ";"
      ])
slipstreamQueryText _ InsertDelegatecall{} = ""
-- A field's contract type can change between code collections, and CREATE OR
-- REPLACE cannot change a function's return type, so the old function is dropped.
slipstreamQueryText _ (CreateFkeyFunction ForeignKeyInfo{..}) = T.concat
  [ "DROP FUNCTION IF EXISTS "
  , textToDoubleQuoteText fkiFunctionName
  , "("
  , tableNameToDoubleQuoteText fkiSourceTableName
  , ");\n\n"
  , "CREATE FUNCTION "
  , textToDoubleQuoteText fkiFunctionName
  , "(\n  lp "
  , tableNameToDoubleQuoteText fkiSourceTableName
  , "\n) RETURNS SETOF "
  , tableNameToDoubleQuoteText fkiDestTableName
  , "\n"
  , if fkiOneToMany then "" else "ROWS 1\n"
  , "LANGUAGE sql STABLE AS "
  , dollarQuote $ T.concat
      [ "\n  SELECT v.*\n  FROM "
      , tableNameToDoubleQuoteText fkiDestTableName
      , " AS v\n"
      , case fkiColumnType of
          SqlJsonb -> T.concat
            [ "  WHERE v.address = COALESCE(\n"
            , "    (lp)."
            , textToDoubleQuoteText fkiColumnName
            , "->>'address',\n"
            , "    CASE WHEN jsonb_typeof((lp)."
            , textToDoubleQuoteText fkiColumnName
            , ") = 'string'\n"
            , "         THEN btrim((lp)."
            , textToDoubleQuoteText fkiColumnName
            , "::text, '\"')\n"
            , "    END\n"
            , "  )\n"
            ]
          _ -> T.concat
            [ "  WHERE v.address = COALESCE(\n"
            , "    (lp)."
            , textToDoubleQuoteText fkiColumnName
            , "::text,\n"
            , "    (lp)."
            , textToDoubleQuoteText fkiColumnName
            , "\n"
            , "  )\n"
            ]
      , if fkiOneToMany then "" else "  LIMIT 1"
      , ";\n"
      ]
  , ";\n\n"
  , "GRANT EXECUTE ON FUNCTION "
  , textToDoubleQuoteText fkiFunctionName
  , "(\n  "
  , tableNameToDoubleQuoteText fkiSourceTableName
  , "\n) TO CURRENT_USER;\n\n"
  , "GRANT SELECT ON "
  , tableNameToDoubleQuoteText fkiDestTableName
  , " TO CURRENT_USER;"
  ]
slipstreamQueryText _ (RefreshMaterializedView _tableName) = T.concat []
  -- [ "REFRESH MATERIALIZED VIEW CONCURRENTLY "
  -- , tableNameToDoubleQuoteText tableName
  -- , ";"
  -- ]
slipstreamQueryText _ NotifyPostgREST = "NOTIFY pgrst, 'reload schema';"
slipstreamQueryText _ (RawSQL t) = t

data ProcessedCollectionRow = ProcessedCollectionRow
  { address :: Address,
    eventInfo :: Maybe (Text, Int),
    collection_name :: Text,
    collection_type ::Text,
    blockHash :: Keccak256,
    transactionHash :: Keccak256,
    blockTimestamp :: UTCTime,
    blockNumber :: Integer,
    collectionDataKeys :: [V.Value],
    collectionDataPath :: Text,
    collectionDataValue :: V.Value
  }
  deriving (Show)

type OutputM m = (MonadLogger m, MonadIO m)

fillEmptyEntries :: Functor f => [f Text] -> [f Text]
fillEmptyEntries = zipWith go [(1 :: Int) ..]
  where
    go i = fmap (\t -> if T.null t then "val_" <> tshow i else t)

fillFirstEmptyEntries :: [(Text, a)] -> [(Text, a)]
fillFirstEmptyEntries = map unFirst . fillEmptyEntries . map First

getTableColumnAndType :: Bool -> CodeCollectionF () -> [(Text, SVMType.Type)] -> [(T.Text, SqlType, Maybe T.Text)]
getTableColumnAndType isEvent cc@(CodeCollection ccs _ _ _ _ _ _ _ _) = mapMaybe go . fillFirstEmptyEntries
  where
    go :: (Text, SVMType.Type) -> Maybe (T.Text, SqlType, Maybe T.Text)
    go (x, y) =
      (\v -> case y of
        SVMType.UnknownLabel s -> (x, v, bool Nothing (Just $ labelToText s) $ Map.member s ccs)
        _ -> (x, v, Nothing)
      ) <$> solidityTypeToSQLType isEvent Nothing cc y

-- Considered partial because I'm assuming the TableColumns will always be in this format:
-- ["\"myCol1\" type1", "\"myCol2\" type2", "\"myCol3\" type3"]

tableUpsert :: [Text] -> Text
tableUpsert = csv . map go
  where
    go x =
      let y = wrapEscapeDouble x
       in wrap1 y " = excluded."

dedupC :: (MonadLogger m, Ord a) => ConduitM a a m ()
dedupC = go Set.empty
  where go seen = await >>= \case
          Just a | not (a `Set.member` seen) -> do
                     yield a
                     go (Set.insert a seen)
          Just _ -> go seen
          Nothing -> pure ()

baseColumns :: TableColumns
baseColumns =
  [ ("address", SqlText)
  , ("block_hash", SqlText)
  , ("block_timestamp", SqlText)
  , ("block_number", SqlText)
  ]

baseEventColumns :: TableColumns
baseEventColumns =
  [ ("address", SqlText)
  , ("block_hash", SqlText)
  , ("transaction_hash", SqlText)
  , ("block_timestamp", SqlText)
  , ("block_number", SqlText)
  , ("transaction_sender", SqlText)
  , ("event_index", SqlDecimal)
  ]

baseEventCollectionColumns :: TableColumns
baseEventCollectionColumns =
  baseEventColumns ++
  [ ("collection_name", SqlText)
  , ("collection_type", SqlText)
  ]

baseMappingColumns :: TableColumns
baseMappingColumns =
  [ ("address", SqlText)
  , ("block_hash", SqlText)
  , ("block_timestamp", SqlText)
  , ("block_number", SqlText)
  , ("collection_name", SqlText)
  , ("collection_type", SqlText)
  ]

notifyPostgREST ::
  OutputM m =>
  ConduitM i SlipstreamQuery m ()
notifyPostgREST = yield NotifyPostgREST

createIndexTable ::
  OutputM m=>
  --
  ContractF () ->
  CodeCollectionF () ->
  (Text, Text) ->
  ConduitM () SlipstreamQuery m [ForeignKeyInfo]
createIndexTable contract cc (creator, n) = do
  let tableName = indexTableName creator n
      -- histTableName = historyTableName creator a n
      cols = getTableColumnAndType False cc $ map (\(x, y) -> (labelToText x, y ^. varType)) $ Map.toList $ contract ^. storageDefs
      contractCols = ["contract_name"]
      codeCols = ["creator"]
      cols' = [(x, t) | (x, t, _) <- cols, t /= SqlJsonbArray]
      fkeys = mapMaybe (\(x, t, mf) -> (\f -> ForeignKeyInfo (x <> "_fkey") tableName (indexTableName creator f) False x t) <$> mf) cols
  yield $ CreateView
    tableName
    storageTableName
    (fst <$> baseColumns)
    contractCols
    codeCols
    [(cols', "data")]
    []
    ["address"]
    []
    (Just ["s.address", "x.creator", "c.contract_name"])
  pure fkeys

createCollectionTable ::
  OutputM m =>
  (Text, Text) ->
  ContractF () ->
  CodeCollectionF () ->
  (Text, [SVMType.Type], SVMType.Type) ->
  ConduitM () SlipstreamQuery m [ForeignKeyInfo]
createCollectionTable (creator, n) c cc (collectionName, keyTypes, valueType) = do
  let tableName = collectionTableName creator n collectionName
      keySqlTypes = (\case
        SVMType.Bytes{} -> SqlBytesKey
        keyType -> fromMaybe SqlText $ solidityTypeToSQLType False (Just c) cc keyType) <$> keyTypes
      keyNames = keyColumnNames keySqlTypes
      keyCount = length keyNames
      lastKeyName = if keyCount <= 1 then "key" else "key" <> tshow keyCount
      nextKeyName = "key" <> tshow (keyCount + 1)
      mStructName = case valueType of
        SVMType.UnknownLabel structName -> Just structName
        SVMType.Struct _ structName -> Just structName
        _ -> Nothing
      mStructVal = map (\(fieldName, fieldType, _) ->
        ( labelToText fieldName
        , maybe SqlText id $ solidityTypeToSQLType
            False
            (Just c)
            cc
            (VarDef.fieldTypeType fieldType)
        )) <$> (structDef c cc =<< mStructName)
      mappingCols = (fst <$> baseMappingColumns)
        ++ maybe ["value"] (const []) mStructVal
  yield $ CreateView
    tableName
    mappingTableName
    mappingCols
    []
    []
    [(keyNames, "key")]
    (maybe [] (\s -> [(s, "value")]) mStructVal)
    (["address", "collection_name"] ++ (fst <$> keyNames))
    [ ([Right "collection_name"], Nothing, wrapEscapeSingleQ $ tableNameCollectionName tableName)
    , ([Right "value"], Just "IS", "NOT NULL")
    , ([Right "value", Left "::text"], Just "NOT IN", "('\"\"', '0', 'false')")
    , ([Left "jsonb_typeof(", Right "value", Left ")"], Just "IS", "NOT NULL")
    -- Only rows whose key object has exactly this collection's key arity are
    -- top-level entries; rows with more keys hold nested array elements/lengths
    -- and rows with fewer keys hold array-length markers.
    , ([Left $ "jsonb_exists(s.\"key\", '" <> lastKeyName <> "')"], Just "", "")
    , ([Left $ "NOT jsonb_exists(s.\"key\", '" <> nextKeyName <> "')"], Just "", "")
    ]
    (Just $ ["s.address", "s.path", "x.creator", "c.contract_name"])
  let addressFK = ForeignKeyInfo (tableNameToTextPostgres $ indexTableName creator n) tableName (indexTableName creator n) False "address" SqlText
  let o2mFK = ForeignKeyInfo (tableNameToTextPostgres tableName) (indexTableName creator n) tableName True "address" SqlText
  pure $ addressFK : o2mFK : case getTableColumnAndType False cc [("value", valueType)] of
    [(x, _, Just f)] -> [ForeignKeyInfo (x <> "_fkey") tableName (indexTableName creator f) False x SqlJsonb]
    _ -> []

createEventArrayTable ::
  OutputM m =>
  (Text, Text, Text) ->
  CodeCollectionF () ->
  (Text, SVMType.Type) ->
  ConduitM () SlipstreamQuery m (Maybe ForeignKeyInfo)
createEventArrayTable (creator, n, e) cc (arr, arrType) = do
  let keyTypes (SVMType.Array t _) = SqlDecimal : keyTypes t
      keyTypes _                   = []
      tableName = eventCollectionTableName creator n e arr
      cols = (fst <$> eventBaseColumnsQuery) ++
        [ "collection_name"
        , "collection_type"
        , "value"
        ]
      keyNames = keyColumnNames $ keyTypes arrType
  $logInfoS "createEventArrayTable/tableExists"  $ T.pack ( "Table Name: " ++ show tableName ++ ", table exists: ")
  $logInfoS "createEventArrayTable/(creator, n, e) " (T.pack $ show (creator, n, e))
  $logInfoS "createEventArrayTable/(arr, arrType) " (T.pack $ show (arr, arrType))
  yield $ CreateView
    tableName
    eventArrayTableName
    cols
    ["contract_name"]
    ["creator"]
    [(keyNames, "key")]
    []
    (["address", "block_hash", "event_index", "collection_name"] ++ (fst <$> keyNames))
    [ ([Right "event_name"], Nothing, wrapEscapeSingleQ $ tableNameEventName tableName)
    , ([Right "collection_name"], Nothing, wrapEscapeSingleQ $ tableNameCollectionName tableName)
    ]
    Nothing
  pure $ case getTableColumnAndType False cc [("value", arrType)] of
    [(x, _, Just f)] -> Just $ ForeignKeyInfo (x <> "_fkey") tableName (indexTableName creator f) False x SqlJsonb
    _ -> Nothing

insertIndexTable ::
  OutputM m =>
  E.ProcessedContract ->
  ConduitM () SlipstreamQuery m ()
insertIndexTable cs =
  let cs' = (\c@E.ProcessedContract {contractData = contractData} -> (c, contractData)) cs
      processContract :: (E.ProcessedContract, Map StoragePath BasicValue) -> [SlipstreamQuery]
      processContract (contract, list) =
          let keySt = baseColumns ++ [("data", SqlJsonb)]
              baseVals =
                [ ValueAddress . E.address,
                  ValueString . T.pack . keccak256ToHex . E.blockHash,
                  ValueString . tshow . E.blockTimestamp,
                  ValueInt False Nothing . E.blockNumber
                ]
              baseRowVals = map (Just . SimpleValue . ($ contract)) baseVals
              dataVals = [Just . ValueMapping . Map.mapKeys ValueString . Map.fromList $ SolidVM.decodeCacheValues list]
              valsForSQL = baseRowVals ++ dataVals
              conflictUpdateCols = ["address", "block_hash", "block_timestamp", "block_number"]
              tblText = tableNameToDoubleQuoteText storageTableName
              dataUpdateSQL = jsonbUpdateClause tblText "data"
          in [ InsertTable storageTableName keySt [valsForSQL] . Just $ OnConflict ["address"] conflictUpdateCols (Just dataUpdateSQL) (Just $ newerBlockClause tblText)
             ]
   in yieldMany $ processContract cs'

insertDelegatecall ::
  OutputM m =>
  Delegatecall ->
  ConduitM () SlipstreamQuery m ()
insertDelegatecall = yield . InsertDelegatecall

insertCollectionTable ::
  OutputM m =>
  [ProcessedCollectionRow] ->
  ConduitM () SlipstreamQuery m ()
insertCollectionTable [] = error "insertCollectionTable: unhandled empty list"
insertCollectionTable maps = do
  let results = processGroupedData maps
  yieldMany results

refreshMaterializedView ::
  -- OutputM m =>
  TableName ->
  ConduitM () SlipstreamQuery m ()
refreshMaterializedView tn = case tableNameContractName tn of
  "" -> pure ()
  _ -> pure () -- yield $ RefreshMaterializedView tn

processGroupedData :: [ProcessedCollectionRow] -> [SlipstreamQuery]
processGroupedData rows@(row:_) =
  case collection_type row of
    "Event Array" -> insertEventArrayTableQuery rows
    _ -> insertCollectionTableQuery rows
processGroupedData [] = []

insertInheritance ::
  OutputM m =>
  Text ->
  Text ->
  [Text] ->
  ConduitM () SlipstreamQuery m ()
insertInheritance _ _ [] = pure ()
insertInheritance creator parent children = yield $ InsertTable
  inheritanceTableName
  [("creator", SqlText), ("parent", SqlText), ("child", SqlText)]
  [Just . SimpleValue . ValueString <$> [creator, parent, child] | child <- children]
  (Just DoNothing)

createFkeyFunctions ::
  OutputM m =>
  [ForeignKeyInfo] ->
  ConduitM () SlipstreamQuery m ()
createFkeyFunctions rows = yieldMany $ CreateFkeyFunction <$> rows

eventBaseColumnsQuery :: [(Text, SqlType)]
eventBaseColumnsQuery =
  [
    ("address", SqlText),
    ("block_hash", SqlText),
    ("transaction_hash", SqlText),
    ("block_timestamp", SqlText),
    ("block_number", SqlText),
    ("transaction_sender", SqlText),
    ("event_index", SqlDecimal)
  ]

keyColumnNames :: [a] -> [(Text, a)]
keyColumnNames = zipWith (\i t -> ("key" <> (if i == 1 then "" else T.pack $ show i), t)) [(1 :: Int)..]

-- A replayed batch re-sends rows Cirrus already holds. Only a newer block may
-- overwrite a row, so a replay updates nothing and the history triggers add no
-- duplicate rows. PBFT finality gives one block per height, so the number alone
-- identifies the block.
newerBlockClause :: Text -> Text
newerBlockClause tblText =
  "excluded.block_number::bigint > " <> tblText <> ".block_number::bigint"

jsonbUpdateClause :: Text -> Text -> Text
jsonbUpdateClause tblText colText = T.concat
  [ colText
  , " = CASE WHEN excluded."
  , colText
  , " IS NOT NULL AND "
  , tblText
  , "."
  , colText
  , " IS NOT NULL "
  , "AND pg_typeof(excluded."
  , colText
  , ") = 'jsonb'::regtype AND pg_typeof("
  , tblText
  , "."
  , colText
  , ") = 'jsonb'::regtype AND jsonb_typeof(excluded."
  , colText
  , ") = 'object' AND jsonb_typeof("
  , tblText
  , "."
  , colText
  , ") = 'object' THEN jsonb_merge_deep("
  , tblText
  , "."
  , colText
  , ", excluded."
  , colText
  , ")"
  , " WHEN excluded."
  , colText
  , " IS NOT NULL THEN excluded."
  , colText
  , " ELSE "
  , tblText
  , "."
  , colText
  , " END"
  ]

insertCollectionTableQuery :: [ProcessedCollectionRow] -> [SlipstreamQuery]
insertCollectionTableQuery [] = []
insertCollectionTableQuery rows =
  concatMap renderInsert groupedRows
  where
    prepareRow m =
      let val = collectionDataValue m
          isObject = case val of
                       V.ValueStruct _ -> True
                       _               -> False
          keyValuePairs =
            [ ValueMapping
              . Map.fromList
              $ concatMap keyValues $ keyColumnNames (collectionDataKeys m)
            , SimpleValue . ValueString $ collectionDataPath m
            , val
            ]
       in (m, isObject,) $ Just <$> keyValuePairs

    -- Store readable keys plus their lossless bytes. Collection views use the
    -- bytes for Solidity bytes/bytesN keys, even when those bytes are valid UTF-8.
    -- Existing rows/views require a clean reindex to populate/use the hex keys.
    keyValues (name, SimpleValue (ValueBytes _ raw)) =
      let hex = decodeUtf8 $ Base16.encode raw
          readable = case decodeUtf8' raw of
            Right text | not (BS.elem 0 raw) -> text
            _ -> "~hex:" <> hex
       in [ (ValueString name, SimpleValue $ ValueString readable)
          , (ValueString $ name <> "_hex", SimpleValue $ ValueString hex)
          ]
    keyValues (name, value) = [(ValueString name, value)]

    preparedRows = map prepareRow rows

    groupedRows =
      map snd $
        partitionWith (\(_, isObj, _) -> isObj) preparedRows

    renderInsert [] = []
    renderInsert group@((_, isMerge, _) : _) =
      let tblName = mappingTableName
          tblText = tableNameToDoubleQuoteText tblName

          onConflictCols = ["address", "path"]

          columns = baseMappingColumns ++ [("key", SqlJsonb), ("path", SqlText), ("value", SqlJsonb)]

          baseFields =
            [ ValueAddress . address,
              ValueString . T.pack . keccak256ToHex . blockHash,
              ValueString . tshow . blockTimestamp,
              ValueInt False Nothing . blockNumber,
              ValueString . collection_name,
              ValueString . collection_type
            ]

          valueTuples =
            map
              ( \(row, _, kvs) ->
                  map (Just . SimpleValue . ($ row)) baseFields ++ kvs
              )
              group

          valueUpdateSQL =
            if isMerge
              then jsonbUpdateClause tblText "value"
              else
                T.concat
                  ["value = COALESCE(excluded.value, ", tblText, ".value)"]

          updateSet =
              [ "address",
                "block_hash",
                "block_timestamp",
                "block_number",
                "collection_name",
                "collection_type"
              ]
       in [InsertTable tblName columns valueTuples . Just $ OnConflict onConflictCols updateSet (Just valueUpdateSQL) (Just $ newerBlockClause tblText)]

insertEventArrayTableQuery :: [ProcessedCollectionRow] -> [SlipstreamQuery]
insertEventArrayTableQuery [] = []
insertEventArrayTableQuery ms =
  case mapMaybe prepareRow ms of
    [] -> []
    rows -> [InsertTable eventArrayTableName columns rows $ Just DoNothing]
  where
    columns = baseEventCollectionColumns ++ [("key", SqlJsonb), ("value", SqlJsonb)]

    prepareRow m = do
      key <- listToMaybe $ collectionDataKeys m
      let baseVals =
            [ ValueAddress . address,
              ValueString . T.pack . keccak256ToHex . blockHash,
              ValueString . T.pack . keccak256ToHex . transactionHash,
              ValueString . tshow . blockTimestamp,
              ValueInt False Nothing . blockNumber,
              const $ ValueString "",
              ValueInt False Nothing . fromIntegral . maybe 0 snd . eventInfo,
              ValueString . collection_name,
              ValueString . collection_type
            ]
      pure $ map (Just . SimpleValue . ($ m)) baseVals ++ [Just key, Just $ collectionDataValue m]

-- Creates tables for all event declarations, stores table name in
-- globals{createdEvents}
createExpandEventTables ::
  OutputM m =>
  ContractF () ->
  CodeCollectionF () ->
  (Text, Text) ->
  ConduitM () SlipstreamQuery m [ForeignKeyInfo]
createExpandEventTables c cc nameParts = fmap concat . mapM go . Map.toList $ c ^. events
  where
    go (evName, ev) = createEventTable nameParts evName ev cc

createEventTable ::
  OutputM m =>
  (Text, Text) ->
  SolidString ->
  EventF () ->
  CodeCollectionF () ->
  ConduitM () SlipstreamQuery m [ForeignKeyInfo]
createEventTable (creator, n) evName ev cc = do
  $logInfoS "createEventTable" . T.pack $ show ev
  let (crtr, cname) = constructTableNameParameters creator n
      evNameText = labelToText evName
      eventTable = EventTableName crtr cname evNameText
      isEvent = True
      evLogToPair (EventLog n' _ t') = (n', t')
      cols = getTableColumnAndType isEvent cc [(x, indexedTypeType y) | (x, y) <- fillFirstEmptyEntries . map evLogToPair $ ev ^. eventLogs]
      fcols = mapMaybe (\(x, t, mf) -> (\f -> ForeignKeyInfo (x <> "_fkey") eventTable (indexTableName creator f) False x t) <$> mf) cols
      arrayNamesAndTypes = [(key, entry) | (key, IndexedType _ (SVMType.Array entry _) _) <- map evLogToPair $ ev ^. eventLogs]
  $logInfoS "keys" (T.pack $ show arrayNamesAndTypes)
  yieldMany $
    (\i ->
      let tableName' = if i then indexedEventTableName eventTable else eventTable
          cols' = (\(x, v, _) -> (x, v)) <$> cols
       in CreateView
            tableName'
            globalEventTableName
            ("id":(fst <$> eventBaseColumnsQuery))
            ["contract_name"]
            ["creator"]
            [(cols', "attributes")]
            []
            ["address", "block_hash", "event_index"]
            [([Right "event_name"], Nothing, wrapEscapeSingleQ $ tableNameEventName tableName')]
            (Just $ ["s.address", "s.block_hash", "s.event_index", "x.creator", "c.contract_name"])
    ) <$> [False] -- , (True, tableNameToText tableName)]
  arrayFkeys <- forM arrayNamesAndTypes $
    createEventArrayTable (crtr, cname, evNameText) cc
  let addressFK = ForeignKeyInfo (tableNameToTextPostgres $ indexTableName creator n) eventTable (indexTableName creator n) False "address" SqlText
  let o2mFK = ForeignKeyInfo (tableNameToTextPostgres eventTable) (indexTableName creator n) eventTable True "address" SqlText
  pure . ([addressFK, o2mFK] ++) $ fcols ++ catMaybes arrayFkeys

-- Function to convert AggregateEvent to ProcessedCollectionRow
aggEventToCollectionRows :: AggregateEvent -> [ProcessedCollectionRow]
aggEventToCollectionRows ae =
  case Action.evArgs ev of
    [] -> []
    args ->
      let (arrayName, arrayElements) = getArraysFromEvents args
      in map (aggEventToCollectionRow ae ev arrayName) arrayElements
  where
    ev = eventEvent ae

aggEventToCollectionRow :: AggregateEvent -> Action.Event -> Text -> (Value, Value) -> ProcessedCollectionRow
aggEventToCollectionRow ae ev arrayName (index, value) =
  ProcessedCollectionRow
    { address = Action.evContractAddress ev,
      eventInfo = Just (Action.evName ev, eventIndex ae),
      collection_name = arrayName,
      collection_type = "Event Array",
      blockHash = eventBlockHash ae,
      transactionHash = Action.evTxHash ev,
      blockTimestamp = eventBlockTimestamp ae,
      blockNumber = eventBlockNumber ae,
      collectionDataKeys = [index],
      collectionDataPath = "", -- event_array inserts do not use the path column
      collectionDataValue = value
    }

getArraysFromEvents :: [(Text, SVMValue.Value)] -> (Text, [(Value, Value)])
getArraysFromEvents evArgs = do
  let li = [(name, SVMValue.renderValue v) | (name, v@(SVMValue.SArray _ _)) <- evArgs]
  case li of
    [] -> ("", [])
    (arrayName, arrayStr):_ ->
         let elements = fromMaybe [] (Aeson.decode (BL.fromStrict $ TE.encodeUtf8 arrayStr) :: Maybe [String])
         in (arrayName, zip (map (SimpleValue . ValueString . T.pack . show) [0 :: Int ..])
                            (map (SimpleValue . ValueString . T.pack) elements))

pipeInsertGlobalEventTable :: OutputM m => [AggregateEvent] -> ConduitM () SlipstreamQuery m ()
pipeInsertGlobalEventTable [] = pure ()
pipeInsertGlobalEventTable aggregatedEvents = do
  $logInfoS "insertGlobalEventTable/query" . T.pack $
    "inserting " ++ show (length aggregatedEvents) ++ " events"
  yield $ insertGlobalEventTableQuery aggregatedEvents

-- | Generates an INSERT SQL statement for the global 'events' table.
--
-- This function creates a SQL INSERT statement that adds a batch of event records
-- to the centralized 'events' table. Unlike event-specific tables that are
-- created dynamically per contract/event type, this global table has a fixed
-- schema and stores all events in a normalized format.
--
-- Event arguments are converted to JSON objects and stored in the 'attributes'
-- column, where each argument name becomes a key and its value becomes the
-- corresponding JSON value.
insertGlobalEventTableQuery :: [AggregateEvent] -> SlipstreamQuery
insertGlobalEventTableQuery aggregatedEvents =
  InsertTable globalEventTableName columns (eventValues <$> aggregatedEvents) (Just DoNothing)
  where
    columns =
      baseEventColumns ++
      [ ("event_name", SqlText)
      , ("attributes", SqlJsonb)
      , ("contract_name", SqlText)
      ]

    eventValues agEv@AggregateEvent {eventEvent = ev} =
      let attributesMap = ValueMapping $
            Map.fromList [(ValueString name, SimpleValue . ValueString . nulSafe $ SVMValue.renderValue v) | (name, v) <- Action.evArgs ev]
       in Just <$>
            [ SimpleValue . ValueAddress $ Action.evContractAddress ev
            , SimpleValue . ValueString . T.pack . keccak256ToHex $ eventBlockHash agEv
            , SimpleValue . ValueString . T.pack . keccak256ToHex $ Action.evTxHash ev
            , SimpleValue . ValueString . tshow $ eventBlockTimestamp agEv
            , SimpleValue . ValueInt False Nothing $ eventBlockNumber agEv
            , SimpleValue . ValueAddress $ Action.evTxSender ev
            , SimpleValue . ValueInt False Nothing . fromIntegral $ eventIndex agEv
            , SimpleValue . ValueString $ Action.evName ev
            , attributesMap
            , SimpleValue . ValueString $ Action.evContractName ev
            ]

    -- jsonb rejects NUL, which a string argument can carry; such a value is
    -- stored as the hex of its UTF-8 bytes, as a bytes value with NUL is.
    nulSafe = decodeValueBytes . TE.encodeUtf8

------------------

-- This is a temporary function that converts solidity types to a sample
-- value...  I am just using this now to convert table creation from the old way
-- (value based when values come through) to the new way (direct from the types
-- when a CC is registered)
solidityTypeToSQLType :: Bool -> Maybe (ContractF ()) -> CodeCollectionF () -> SVMType.Type -> Maybe SqlType
solidityTypeToSQLType _ _ _ SVMType.Bool = Just SqlBool
solidityTypeToSQLType _ _ _ SVMType.Int{} = Just SqlDecimal
solidityTypeToSQLType _ _ _ SVMType.String{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.Bytes{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.UserDefined{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.Decimal = Just SqlDecimal
solidityTypeToSQLType _ _ _ SVMType.Address{} = Just SqlText
solidityTypeToSQLType isEvent _ _ SVMType.Array{} = Just $ if isEvent then SqlJsonb else SqlJsonbArray
solidityTypeToSQLType _ _ _ SVMType.Mapping{} = Nothing -- Just SqlJsonb
solidityTypeToSQLType _ mc cc (SVMType.UnknownLabel l) = Just . maybe SqlText (const SqlJsonb) $ (\c -> structDef c cc l) =<< mc
solidityTypeToSQLType _ _ _ SVMType.Struct{} = Just SqlJsonb
solidityTypeToSQLType _ _ _ SVMType.Enum{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.Contract{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.Error{} = Just SqlText
solidityTypeToSQLType _ _ _ SVMType.Variadic = Just SqlJsonb


------------------

solidityValueToText :: SolidityValue -> Text
solidityValueToText (SolidityValueAsString x) = escapeQuestionMarks . escapeQuotes $ V.unEscapeStringValue x
solidityValueToText (SolidityBool x) = tshow x
solidityValueToText (SolidityNum x) = tshow x
solidityValueToText (SolidityBytes x) = escapeQuestionMarks . escapeQuotes $ tshow x
solidityValueToText (SolidityArray x) = escapeQuestionMarks . escapeSingleQuotes . decodeUtf8 . BL.toStrict $ Aeson.encode x
solidityValueToText x@(SolidityObject _) = escapeQuestionMarks . escapeSingleQuotes . decodeUtf8 . BL.toStrict $ Aeson.encode x

valueToSQLText' :: Bool -> Value -> Maybe Text
valueToSQLText' _ (SimpleValue (ValueBool x)) = Just $ if x then "true" else "false"
valueToSQLText' _ (SimpleValue (ValueInt _ _ v)) = Just $ tshow v
valueToSQLText' _ (SimpleValue (ValueString s)) = Just $ escapeQuestionMarks s
valueToSQLText' _ (SimpleValue (ValueAddress (Address 0))) = Just ""
valueToSQLText' _ (SimpleValue (ValueAddress (Address addr))) =
  Just . T.pack $ printf "%040x" (fromIntegral addr :: Integer)
valueToSQLText' _ (SimpleValue (ValueBytes _ bytes)) = Just . escapeQuestionMarks $ decodeValueBytes bytes
valueToSQLText' _ (ValueEnum _ _ index) = Just . T.pack $ show index
valueToSQLText' _ (ValueContract addr) =
  if addr == 0
    then Just ""
    else Just . T.pack $ show addr
valueToSQLText' _ ValueFunction{} = Nothing
valueToSQLText' z (ValueMapping m) = Just
  . decodeUtf8
  . BL.toStrict
  . Aeson.encode
  . MapWrapper
  . aesonHelper
  . Map.fromList
  . mapMaybe (\(k,v) -> (,) <$> valueToSQLText' z (SimpleValue k) <*> valueToSQLText' z v)
  $ Map.toList m
valueToSQLText' _ ValueArrayFixed{} = Nothing
valueToSQLText' _ ValueArrayDynamic{} = Nothing
valueToSQLText' _ struct@ValueStruct{} = solidityValueToText <$> valueToSolidityValue struct
valueToSQLText' _ x = solidityValueToText <$> valueToSolidityValue x

valueToSQLText :: SqlType -> Value -> Maybe Text
valueToSQLText t v =
  let v' = wrapEscapeSingle <$> valueToSQLText' True v
      pref = case t of
        SqlJsonb      -> "to_jsonb("
        SqlJsonbArray -> "to_jsonb("
        _ -> ""
      suff = case t of
        SqlJsonbArray -> "::jsonb)"
        SqlJsonb -> case v of
          SimpleValue ValueBool{} -> "::boolean)"
          SimpleValue ValueInt{} -> "::numeric)"
          ValueEnum{} -> "::numeric)"
          ValueMapping{} -> "::jsonb)"
          ValueStruct{} -> "::jsonb)"
          _ -> "::text)"
        _ -> ""
   in (\w -> pref <> w <> suff) <$> v'

storageTableName :: TableName
storageTableName = indexTableName "" "storage"

storageHistoryTableName :: TableName
storageHistoryTableName = historyTableName "" "storage"

globalEventTableName :: TableName
globalEventTableName = indexTableName "" "event"

contractTableName :: TableName
contractTableName = indexTableName "" "contract"

codeTableName :: TableName
codeTableName = indexTableName "" "code"

-- | (creator, parent, child) for every derivation seen in any code collection.
-- Views select the contracts deriving from theirs out of this table; rows are only
-- ever added, so a later collection that holds a subset of the children (or none)
-- leaves the view's contents alone.
inheritanceTableName :: TableName
inheritanceTableName = indexTableName "" "contract_inheritance"

mappingTableName :: TableName
mappingTableName = indexTableName "" "mapping"

mappingHistoryTableName :: TableName
mappingHistoryTableName = historyTableName "" "mapping"

eventArrayTableName :: TableName
eventArrayTableName = indexTableName "" "event_array"

initialSlipstreamQueries :: [SlipstreamQuery]
initialSlipstreamQueries =
  [ {-CreateTable
      storageTableName
      [ ("address", SqlText)
      , ("block_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("data", SqlJsonb)
      ]
      ["address"]
      Nothing
  , -}
    CreateTable
      storageHistoryTableName
      [ ("address", SqlText)
      , ("block_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("data", SqlJsonb)
      , ("valid_from", SqlTimestamp)
      , ("valid_to", SqlTimestamp)
      ]
      []
      Nothing
      [("storage_history_idx", ["address","valid_to"])]
  , RawSQL $ dropHistoryPrimaryKeySQL "history@storage"
{-  , CreateTable
      contractTableName
      [ ("address", SqlText)
      , ("creator", SqlText)
      , ("contract_name", SqlText)
      ]
      ["address", "creator", "contract_name"]
      (Just $ Foreign "contract_storage" ["address"] storageTableName ["address"])-}
  , CreateTable
      mappingTableName
      [ ("address", SqlText)
      , ("block_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("collection_name", SqlText)
      , ("collection_type", SqlText)
      , ("key", SqlJsonb)
      , ("path", SqlText)
      , ("value", SqlJsonb)
      ]
      ["address", "path"]
      Nothing -- (Just $ Foreign "contract_mapping" ["address"] storageTableName ["address"])
      []
  , CreateTable
      mappingHistoryTableName
      [ ("address", SqlText)
      , ("block_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("collection_name", SqlText)
      , ("collection_type", SqlText)
      , ("key", SqlJsonb)
      , ("path", SqlText)
      , ("value", SqlJsonb)
      , ("valid_from", SqlTimestamp)
      , ("valid_to", SqlTimestamp)
      ]
      []
      Nothing
      [("mapping_history_idx", ["address","path","valid_to"])]
  , RawSQL $ dropHistoryPrimaryKeySQL "history@mapping"
  , CreateTable
      globalEventTableName
      [ ("id", SqlSerial)
      , ("address", SqlText)
      , ("block_hash", SqlText)
      , ("transaction_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("transaction_sender", SqlText)
      , ("event_index", SqlDecimal)
      , ("event_name", SqlText)
      , ("attributes", SqlJsonb)
      , ("contract_name", SqlText)
      ]
      ["address", "block_hash", "event_index"]
      Nothing -- (Just $ Foreign "contract_event" ["address"] storageTableName ["address"])
      []
  , RawSQL "ALTER TABLE event ADD COLUMN IF NOT EXISTS contract_name text;"
  , CreateTable
      eventArrayTableName
      [ ("address", SqlText)
      , ("block_hash", SqlText)
      , ("transaction_hash", SqlText)
      , ("block_timestamp", SqlText)
      , ("block_number", SqlText)
      , ("transaction_sender", SqlText)
      , ("event_name", SqlText)
      , ("event_index", SqlDecimal)
      , ("collection_name", SqlText)
      , ("collection_type", SqlText)
      , ("key", SqlJsonb)
      , ("value", SqlJsonb)
      ]
      ["address", "block_hash", "event_index", "collection_name", "key"]
      Nothing -- (Just $ Foreign "event_event_array" ["address", "block_hash", "event_index"] globalEventTableName ["address", "block_hash", "event_index"])
      []
  , CreateTable
      inheritanceTableName
      [ ("creator", SqlText)
      , ("parent", SqlText)
      , ("child", SqlText)
      ]
      ["creator", "parent", "child"]
      Nothing
      []
  , RawSQL backfillInheritanceSQL
  , RawSQL genericBaseTableIndexesSQL
  , RawSQL eventStatisticsAnalyzeSQL
  , RawSQL "DROP INDEX IF EXISTS mapping_idx, storage_status_address_idx;"
  , RawSQL jsonbMergeDeepSQL
  , RawSQL jsonbObjToArraySQL
  , RawSQL postgrestPreRequestSQL
  , RawSQL upsertViewSQL
  , CreateFkeyFunction $ ForeignKeyInfo "storage" (indexTableName "" "event") (indexTableName "" "storage") False "address" SqlText
  , CreateFkeyFunction $ ForeignKeyInfo "event" (indexTableName "" "storage") (indexTableName "" "event") True "address" SqlText
  , CreateFkeyFunction $ ForeignKeyInfo "storage" (indexTableName "" "mapping") (indexTableName "" "storage") False "address" SqlText
  , CreateFkeyFunction $ ForeignKeyInfo "mapping" (indexTableName "" "storage") (indexTableName "" "mapping") True "address" SqlText
  , CreateFkeyFunction $ ForeignKeyInfo "storage" (indexTableName "" "contract") (indexTableName "" "storage") True "address" SqlText
  , CreateFkeyFunction $ ForeignKeyInfo "contract" (indexTableName "" "storage") (indexTableName "" "contract") True "address" SqlText
  ]

-- History rows are deduplicated by newerBlockClause, so the old primary keys
-- only cost writes. The check keeps later startups from locking the table.
dropHistoryPrimaryKeySQL :: Text -> Text
dropHistoryPrimaryKeySQL tbl = T.concat
  [ "DO $$ BEGIN IF EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = '\"", tbl, "\"'::regclass"
  , " AND conname = '", tbl, "_pkey') THEN "
  , "ALTER TABLE \"", tbl, "\" DROP CONSTRAINT IF EXISTS \"", tbl, "_pkey\"; END IF; END $$;"
  ]

genericBaseTableIndexesSQL :: Text
genericBaseTableIndexesSQL = T.unlines
  [ "CREATE INDEX IF NOT EXISTS history_mapping_lookup_idx"
  , "  ON \"history@mapping\" (address, collection_name, ((key->>'key')), valid_from, valid_to);"
  , ""
    -- Value-at-date lookups (valid_from <= d AND valid_to >= d) need valid_to
    -- first: with valid_from leading, the scan visits every version of the key
    -- up to d (tens of thousands for an oracle price) before valid_to filters
    -- them to one. With valid_to leading only the versions still valid at d
    -- are visited, which is one plus the future ones.
  , "CREATE INDEX IF NOT EXISTS history_mapping_valid_to_idx"
  , "  ON \"history@mapping\" (address, collection_name, ((key->>'key')), valid_to, valid_from);"
  , ""
  , "CREATE INDEX IF NOT EXISTS mapping_collection_key_address_idx"
  , "  ON mapping (collection_name, ((key->>'key')), address);"
  , ""
  , "CREATE INDEX IF NOT EXISTS mapping_address_collection_key_idx"
  , "  ON mapping (address, collection_name, ((key->>'key')));"
  , ""
  , "CREATE INDEX IF NOT EXISTS mapping_balances_key_value_address_idx"
  , "  ON mapping (((key->>'key')), value DESC, address)"
  , "  WHERE collection_name = '_balances'"
  , "    AND value IS NOT NULL"
  , "    AND (value)::text <> ALL (ARRAY['\"\"', '0', 'false'])"
  , "    AND jsonb_typeof(value) IS NOT NULL;"
  , ""
  , "CREATE INDEX IF NOT EXISTS mapping_collection_address_idx"
  , "  ON mapping (collection_name, address)"
  , "  WHERE value IS NOT NULL"
  , "    AND (value)::text <> ALL (ARRAY['\"\"', '0', 'false'])"
  , "    AND jsonb_typeof(value) IS NOT NULL;"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_name_sender_timestamp_idx"
  , "  ON event (event_name, transaction_sender, block_timestamp DESC);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_address_name_timestamp_idx"
  , "  ON event (address, event_name, block_timestamp DESC);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_name_timestamp_idx"
  , "  ON event (event_name, block_timestamp DESC);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_timestamp_idx"
  , "  ON event (block_timestamp DESC);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_block_number_idx"
  , "  ON event ((block_number::numeric), event_index);"
  , ""
    -- Lookups by transaction hash and by an address in any of its roles
    -- (sender, emitting contract, or the to/from/recipient/stratoRecipient
    -- attribute). Without these each one scans the whole table; a crawler
    -- fanning them out through the explorer filled the PostgREST pool and
    -- took an RPC node down on 2026-11-01. The attribute indexes are hash,
    -- not btree: an attribute holds whatever the contract emitted, and a
    -- btree entry over about 2.7 kB fails the INSERT (SQLSTATE 54000), which
    -- would stop ingestion; only equality is needed. They are partial to
    -- skip the rows without the attribute. The planner cannot use a partial
    -- index's statistics for the 6-way OR the explorer sends, so the
    -- extended statistics on the same expressions are what let it estimate
    -- that query and pick the bitmap plan over a walk of event_timestamp_idx.
  , "CREATE INDEX IF NOT EXISTS event_transaction_hash_idx"
  , "  ON event (transaction_hash);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_transaction_sender_idx"
  , "  ON event (transaction_sender);"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_attr_to_hash_idx"
  , "  ON event USING hash ((attributes->>'to'))"
  , "  WHERE (attributes->>'to') IS NOT NULL;"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_attr_from_hash_idx"
  , "  ON event USING hash ((attributes->>'from'))"
  , "  WHERE (attributes->>'from') IS NOT NULL;"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_attr_recipient_hash_idx"
  , "  ON event USING hash ((attributes->>'recipient'))"
  , "  WHERE (attributes->>'recipient') IS NOT NULL;"
  , ""
  , "CREATE INDEX IF NOT EXISTS event_attr_strato_recipient_hash_idx"
  , "  ON event USING hash ((attributes->>'stratoRecipient'))"
  , "  WHERE (attributes->>'stratoRecipient') IS NOT NULL;"
  , ""
    -- The btree versions of the four, created by hand on the mainnet rpc
    -- nodes before this code existed.
  , "DROP INDEX IF EXISTS event_attr_to_idx, event_attr_from_idx,"
  , "  event_attr_recipient_idx, event_attr_strato_recipient_idx;"
  , ""
  , "CREATE STATISTICS IF NOT EXISTS event_attr_to_stats"
  , "  ON (attributes->>'to') FROM event;"
  , ""
  , "CREATE STATISTICS IF NOT EXISTS event_attr_from_stats"
  , "  ON (attributes->>'from') FROM event;"
  , ""
  , "CREATE STATISTICS IF NOT EXISTS event_attr_recipient_stats"
  , "  ON (attributes->>'recipient') FROM event;"
  , ""
  , "CREATE STATISTICS IF NOT EXISTS event_attr_strato_recipient_stats"
  , "  ON (attributes->>'stratoRecipient') FROM event;"
  ]

-- CREATE STATISTICS only defines the statistics above: they hold no data
-- until event is analysed, and autoanalyze waits for a tenth of the table to
-- change. Until then the planner assumes that an attribute value matches 0.5%
-- of the rows and walks event_timestamp_idx instead of using the hash
-- indexes. The check keeps later startups from sampling the table again; an
-- empty table never fills them, and analysing it costs nothing. It must never
-- stop slipstream from starting.
eventStatisticsAnalyzeSQL :: Text
eventStatisticsAnalyzeSQL = T.unlines
  [ "DO $fn$"
  , "BEGIN"
  , "  IF EXISTS (SELECT 1 FROM pg_stats_ext_exprs"
  , "              WHERE schemaname = current_schema() AND tablename = 'event' AND n_distinct IS NULL) THEN"
  , "    ANALYZE event;"
  , "  END IF;"
  , "EXCEPTION WHEN OTHERS THEN"
  , "  RAISE WARNING 'event statistics not collected: %', SQLERRM;"
  , "END;"
  , "$fn$;"
  ]

-- PostgREST runs this inside every request's transaction (db-pre-request in
-- postgrest-packager) to cap the request's statements. It lives here rather
-- than in the PostgREST image because slipstream always writes to the
-- primary, while an API node's PostgREST may read a replica, where any DDL
-- is refused. The limit comes from the strato.postgrest_statement_timeout
-- setting PostgREST carries on its connections (POSTGREST_STATEMENT_TIMEOUT),
-- so each PostgREST keeps its own value; set_config's third argument scopes
-- it to the transaction, so the indexer's sessions are never affected.
postgrestPreRequestSQL :: Text
postgrestPreRequestSQL = T.unlines
  [ "CREATE OR REPLACE FUNCTION postgrest_pre_request() RETURNS void AS $fn$"
  , "  SELECT set_config('statement_timeout',"
  , "    coalesce(nullif(current_setting('strato.postgrest_statement_timeout', true), ''), '60s'),"
  , "    true);"
  , "$fn$ LANGUAGE sql;"
  ]

jsonbMergeDeepSQL :: Text
jsonbMergeDeepSQL = T.unlines
  [ "CREATE OR REPLACE FUNCTION jsonb_merge_deep(a jsonb, b jsonb) RETURNS jsonb AS $fn$"
  , "DECLARE result jsonb; key text; arr_obj jsonb; i int; len int;"
  , "BEGIN"
  , "  IF jsonb_typeof(a) = 'array' AND jsonb_typeof(b) = 'object' THEN"
  , "    arr_obj := '{}'::jsonb;"
  , "    FOR i IN 0..jsonb_array_length(a)-1 LOOP"
  , "      arr_obj := jsonb_set(arr_obj, ARRAY[i::text], a->i);"
  , "    END LOOP;"
  , "    RETURN jsonb_merge_deep(arr_obj, b);"
  , "  END IF;"
  , "  IF jsonb_typeof(a) = 'object' AND jsonb_typeof(b) = 'object' THEN"
  , "    result := a;"
  , "    FOR key IN SELECT jsonb_object_keys(b) LOOP"
  , "      IF result ?? key THEN"
  , "        result := jsonb_set(result, ARRAY[key], jsonb_merge_deep(result->key, b->key));"
  , "      ELSE"
  , "        result := jsonb_set(result, ARRAY[key], b->key);"
  , "      END IF;"
  , "    END LOOP;"
  , "    IF result ?? '_length' THEN"
  , "      len := (result->>'_length')::int;"
  , "      FOR key IN SELECT jsonb_object_keys(result) LOOP"
  , "        IF key ~ '^[0-9]+$' AND key::int >= len THEN"
  , "          result := result - key;"
  , "        END IF;"
  , "      END LOOP;"
  , "    END IF;"
  , "    RETURN result;"
  , "  END IF;"
  , "  RETURN b;"
  , "END;"
  , "$fn$ LANGUAGE plpgsql IMMUTABLE;"
  ]

-- | Replace a Cirrus view without losing the fkey functions attached to it.
-- PostgREST discovers relationships between views through functions that take or
-- return the view's row type, so dropping a view cascades to all of them. Only
-- the functions belonging to contracts in the code collection being registered
-- get recreated afterwards, which is why a partial upload used to break the
-- relationships of every other contract pointing at (or pointed to by) the view.
--
-- CREATE OR REPLACE VIEW keeps the view's identity, so nothing is dropped when
-- the columns are unchanged or only appended to. When Postgres refuses (a column
-- was removed, reordered or retyped) the dependent functions are captured,
-- the view is dropped and recreated, and the functions are replayed. A function
-- that no longer compiles against the new columns is a stale relationship and is
-- left dropped.
upsertViewSQL :: Text
upsertViewSQL = T.unlines
  [ "CREATE OR REPLACE PROCEDURE slipstream_upsert_view(vname text, vbody text) AS $fn$"
  , "DECLARE defs text[]; d text;"
  , "BEGIN"
  , "  BEGIN"
  , "    EXECUTE format('CREATE OR REPLACE VIEW %I AS %s', vname, vbody);"
  , "    RETURN;"
  , "  EXCEPTION WHEN invalid_table_definition THEN NULL;"
  , "  END;"
  , "  SELECT array_agg(pg_get_functiondef(p.oid)) INTO defs"
  , "    FROM pg_proc p, pg_class c"
  , "   WHERE c.oid = to_regclass(format('%I', vname))"
  , "     AND p.prokind = 'f'"
  , "     AND (p.prorettype = c.reltype OR c.reltype = ANY (p.proargtypes));"
  , "  EXECUTE format('DROP VIEW IF EXISTS %I CASCADE', vname);"
  , "  EXECUTE format('CREATE VIEW %I AS %s', vname, vbody);"
  , "  FOREACH d IN ARRAY coalesce(defs, '{}') LOOP"
  , "    BEGIN"
  , "      EXECUTE d;"
  , "    EXCEPTION WHEN OTHERS THEN"
  , "      RAISE WARNING 'slipstream_upsert_view(%): not restoring stale function: %', vname, SQLERRM;"
  , "    END;"
  , "  END LOOP;"
  , "END;"
  , "$fn$ LANGUAGE plpgsql;"
  ]

-- | Views created before the inheritance table existed carry their derived
-- contracts inline (c.contract_name = 'Parent' OR c.contract_name = 'Child' ...),
-- and that list is the only record of them on a node that does not resync. Copy
-- it into the table so the first redefinition of such a view keeps its children.
-- The columns are varchar, so Postgres prints each comparison with a cast,
-- ((c.contract_name)::text = 'Child'::text); [):tex]* skips that cast. The
-- pattern avoids '?' because these startup queries go through pgQuery, which
-- reads it as a parameter placeholder.
-- The view's own contract is always the first name in the list. Views already in
-- the new form contain no such comparison and contribute nothing, so this is safe
-- to run on every start. It must never stop slipstream from starting.
backfillInheritanceSQL :: Text
backfillInheritanceSQL = T.unlines
  [ "DO $fn$"
  , "BEGIN"
  , "  INSERT INTO " <> tableNameToDoubleQuoteText inheritanceTableName <> " (creator, parent, child)"
  , "  SELECT DISTINCT v.creator, v.names[1], child"
  , "    FROM (SELECT (regexp_match(definition, 'x\\.creator[):tex]* = ''([^'']*)'''))[1] AS creator,"
  , "                 ARRAY(SELECT m[1] FROM regexp_matches(definition, 'c\\.contract_name[):tex]* = ''([^'']*)''', 'g') AS m) AS names"
  , "            FROM pg_views WHERE schemaname = current_schema()) v,"
  , "         unnest(v.names[2:]) AS child"
  , "   WHERE v.creator IS NOT NULL"
  , "  ON CONFLICT DO NOTHING;"
  , "EXCEPTION WHEN OTHERS THEN"
  , "  RAISE WARNING 'contract_inheritance backfill skipped: %', SQLERRM;"
  , "END;"
  , "$fn$;"
  ]

jsonbObjToArraySQL :: Text
jsonbObjToArraySQL = T.unlines
  [ "CREATE OR REPLACE FUNCTION jsonb_obj_to_array(obj jsonb) RETURNS jsonb AS $fn$"
  , "SELECT COALESCE((SELECT jsonb_agg(val ORDER BY idx::int) FROM jsonb_each(obj) AS e(idx, val) WHERE idx != '_length'), '[]'::jsonb);"
  , "$fn$ LANGUAGE sql IMMUTABLE;"
  ]

-- Batch only the standard storage/mapping upserts. DDL, events and unknown
-- conflict policies remain barriers. Intermediate versions go directly to
-- history; the final current-state writes retain the existing history triggers.
batchStateQueries :: [SlipstreamQuery] -> [SlipstreamQuery]
batchStateQueries = go
  where
    go [] = []
    go queries@(q : rest)
      | Just _ <- stateKind q =
          let (state, following) = span (maybe False (const True) . stateKind) queries
              storage = filter ((== Just False) . stateKind) state
              mapping = filter ((== Just True) . stateKind) state
          in batch False storage ++ batch True mapping ++ go following
      | otherwise = q : go rest
    batch _ [] = []
    batch isMapping rows
      | length rows < 2 = rows
      | otherwise = [RawSQL $ bulkStateSQL isMapping rows]

stateKind :: SlipstreamQuery -> Maybe Bool
stateKind InsertTable {tableName = name, tableColumns = cols, values = rows,
                       onConflict = Just (OnConflict keys updates extra condition)}
  | name == storageTableName, cols == baseColumns ++ [("data", SqlJsonb)],
    keys == ["address"], updates == (fst <$> baseColumns),
    extra == Just (jsonbUpdateClause table "data"), condition == Just (newerBlockClause table),
    validRows && all (all (/= Nothing)) rows = Just False
  | name == mappingTableName,
    cols == baseMappingColumns ++ [("key", SqlJsonb), ("path", SqlText), ("value", SqlJsonb)],
    keys == ["address", "path"], updates == (fst <$> baseMappingColumns),
    extra `elem` [Just (jsonbUpdateClause table "value"), Just "value = COALESCE(excluded.value, \"mapping\".value)"],
    condition == Just (newerBlockClause table), validRows && all (all (/= Nothing) . take 6) rows = Just True
  where
    table = tableNameToDoubleQuoteText name
    positions = map (\key -> fromMaybe (-1) $ lookup key $ zip (fst <$> cols) [0..]) keys
    rowKeys = map (\row -> map (row !!) positions) rows
    validRows = all ((== length cols) . length) rows && all (all (/= Nothing)) rowKeys
      && Set.size (Set.fromList rowKeys) == length rows
stateKind _ = Nothing

bulkStateSQL :: Bool -> [SlipstreamQuery] -> Text
bulkStateSQL isMapping queries = T.concat
  [ "CREATE TEMP TABLE IF NOT EXISTS ", tmp, " (LIKE ", table, ", _rank bigint, _last bigint, _until timestamp);"
  , "TRUNCATE ", tmp, ";"
  , "DO $batch$ BEGIN IF to_regprocedure('pg_temp.slip_fold(jsonb,jsonb,boolean)') IS NULL THEN "
  , "EXECUTE $fn$ CREATE FUNCTION pg_temp.slip_fold(old jsonb, new jsonb, merge boolean) RETURNS jsonb LANGUAGE sql IMMUTABLE AS 'SELECT CASE WHEN new IS NULL THEN old WHEN merge AND jsonb_typeof(old) = ''object'' AND jsonb_typeof(new) = ''object'' THEN public.jsonb_merge_deep(old,new) ELSE new END' $fn$;"
  , "EXECUTE 'CREATE AGGREGATE pg_temp.slip_merge(jsonb,boolean) (SFUNC=pg_temp.slip_fold, STYPE=jsonb)'; END IF; END $batch$;"
  , "INSERT INTO ", tmp, " WITH incoming(", names, ",_ordinal,_merge) AS (VALUES ", T.intercalate "," incoming, "),"
  , "eligible AS (SELECT i.* FROM (SELECT *,max(block_number::bigint) OVER (PARTITION BY ", keys, " ORDER BY _ordinal ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS _previous FROM incoming) i LEFT JOIN ", table, " old USING (", keys, ") WHERE (i._previous IS NULL OR i.block_number::bigint > i._previous) AND (old.address IS NULL OR i.block_number::bigint > old.block_number::bigint)),"
  , "ranked AS (SELECT ", names, ",_merge,row_number() OVER (PARTITION BY ", keys, " ORDER BY _ordinal) AS _rank FROM eligible),"
  , "seeded AS (SELECT ", names, ",_merge,_rank FROM ranked UNION ALL SELECT ", seedCols, ",false,0::bigint FROM (SELECT * FROM ranked WHERE _rank=1) k LEFT JOIN ", table, " old USING (", keys, ")),"
  , "merged AS (SELECT ", stateCols, ",_rank,max(_rank) OVER (PARTITION BY ", keys, ") AS _last,lead(block_timestamp::timestamp,1,'infinity'::timestamp) OVER (PARTITION BY ", keys, " ORDER BY _rank) AS _until FROM seeded) SELECT * FROM merged WHERE _rank > 0;"
  , "UPDATE ", history, " h SET valid_to=t.block_timestamp::timestamp FROM ", tmp, " t WHERE t._rank=1 AND ", joinKeys "h" "t", " AND h.valid_to='infinity'::timestamp;"
  , "INSERT INTO ", history, " (", names, ",valid_from,valid_to) SELECT ", names, ",block_timestamp::timestamp,_until FROM ", tmp, " WHERE _rank<_last;"
  , "INSERT INTO ", table, " (", names, ") SELECT ", names, " FROM ", tmp, " WHERE _rank=_last ON CONFLICT (", keys, ") DO UPDATE SET ", T.intercalate "," [c <> "=excluded." <> c | c <- cols, c /= "key", c /= "path"], " WHERE ", newerBlockClause table, ";"
  ]
  where
    table = if isMapping then "\"mapping\"" else "\"storage\""
    history = if isMapping then "\"history@mapping\"" else "\"history@storage\""
    tmp = if isMapping then "pg_temp.slip_mapping" else "pg_temp.slip_storage"
    cols = if isMapping then ["address","block_hash","block_timestamp","block_number","collection_name","collection_type","key","path","value"] else ["address","block_hash","block_timestamp","block_number","data"]
    names = T.intercalate "," $ map wrapEscapeDouble cols
    keyCols = if isMapping then ["address","path"] else ["address"]
    keys = T.intercalate "," keyCols
    payload = if isMapping then "value" else "data"
    partition = "PARTITION BY " <> keys <> " ORDER BY _rank ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"
    stateCols = T.intercalate "," [if c == payload then "pg_temp.slip_merge(" <> c <> ",_merge) OVER (" <> partition <> ")" else if c == "key" then "first_value(key) OVER (" <> partition <> ")" else wrapEscapeDouble c | c <- cols]
    seedCols = T.intercalate "," [if c `elem` keyCols then "k." <> c else if c == "key" then "CASE WHEN old.address IS NULL THEN k.key ELSE old.key END" else "old." <> wrapEscapeDouble c | c <- cols]
    joinKeys a b = T.intercalate " AND " [a <> "." <> c <> "=" <> b <> "." <> c | c <- keyCols]
    incoming = concat $ zipWith render [1 :: Int ..] [(q,row) | q@InsertTable {values = rows} <- queries, row <- rows]
    render ordinal (InsertTable {tableColumns = columns, onConflict = policy}, row) =
      let merge = case policy of
            Just OnConflict {extraSQL = Just extra} -> extra == jsonbUpdateClause table payload
            _ -> False
          fields = [fromMaybe "NULL" (valueToSQLText typ =<< val) <> "::" <> sqlTypePostgres typ | ((_,typ),val) <- zip columns row]
      in ["(" <> T.intercalate "," (fields ++ [tshow ordinal, if merge then "true" else "false"]) <> ")"]
    render _ _ = []
