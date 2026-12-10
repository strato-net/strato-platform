-- library for all sql query formatting functions
{-# LANGUAGE OverloadedStrings #-}

module Blockchain.Slipstream.QueryFormatHelper where

import Blockchain.Strato.Model.Keccak256 (hash, keccak256ToHex)
import Data.Char (isAlphaNum, isAscii)
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as AesonKey
import qualified Data.ByteString as B
import qualified Data.Map as Map
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Text.Printf (printf)

data SqlType = SqlBool | SqlDecimal | SqlText | SqlBytesKey | SqlJsonb | SqlJsonbArray | SqlTimestamp | SqlSerial deriving (Eq, Ord, Show)

sqlTypePostgres :: SqlType -> Text
sqlTypePostgres SqlBool      = "bool"
sqlTypePostgres SqlDecimal   = "decimal"
sqlTypePostgres SqlText      = "text"
sqlTypePostgres SqlBytesKey  = "text"
sqlTypePostgres SqlJsonb      = "jsonb"
sqlTypePostgres SqlJsonbArray = "jsonb"
sqlTypePostgres SqlTimestamp = "timestamp"
sqlTypePostgres SqlSerial    = "serial"

-- TODO: Refactor this type before someone external sees it
data TableName
  = IndexTableName
      { itCreator :: T.Text,
        itContractName :: T.Text
      }
  | HistoryTableName -- technically the same as index, but logically different
      { htCreator :: T.Text,
        htContractName :: T.Text
      }
  | EventTableName
      { etCreator :: T.Text,
        etContractName :: T.Text,
        etEventName :: T.Text
      }
  | CollectionTableName
      { mtCreator :: T.Text,
        mtContractName :: T.Text,
        mtCollectionName :: T.Text
      }
  | EventCollectionTableName
      { ectCreator :: T.Text,
        ectContractName :: T.Text,
        ectEventName :: T.Text,
        ectCollectionName :: T.Text
      }
  | AbstractTableName
      { atCreator :: T.Text,
        atContractName :: T.Text
      }
  deriving (Show, Eq, Ord)

type TableColumns = [(T.Text, SqlType)]

tshow :: Show a => a -> T.Text
tshow = T.pack . show

csv :: [T.Text] -> T.Text
csv = T.intercalate ",\n    "

csv' :: [T.Text] -> T.Text
csv' = T.intercalate "dream,\n    "

wrap :: T.Text -> T.Text -> T.Text -> T.Text
wrap b e x = T.concat [b, x, e]

wrap1 :: T.Text -> T.Text -> T.Text
wrap1 t = wrap t t

wrapSingleQuotes :: T.Text -> T.Text
wrapSingleQuotes = wrap1 "\'"

wrapDoubleQuotes :: T.Text -> T.Text
wrapDoubleQuotes = wrap1 "\""

wrapParens :: T.Text -> T.Text
wrapParens = wrap "(" ")"

wrapAndEscape :: [T.Text] -> T.Text
wrapAndEscape = wrapParens . csv

wrapEscapeSingle :: T.Text -> T.Text
wrapEscapeSingle = wrapSingleQuotes . escapeSingleQuotes

-- Persistent treats question marks as placeholders even inside SQL literals.
-- Escape them at the leaf so nested SQL bodies are not escaped twice.
wrapEscapeSingleQ :: T.Text -> T.Text
wrapEscapeSingleQ = wrapSingleQuotes . escapeQuestionMarks . escapeSingleQuotes

wrapEscapeDouble :: T.Text -> T.Text
wrapEscapeDouble = wrapDoubleQuotes . escapeQuestionMarks . escapeIdentifierQuotes

wrapAndEscapeSingle :: [T.Text] -> T.Text
wrapAndEscapeSingle = wrapParens . csv . map wrapEscapeSingle

wrapAndEscapeDouble :: [T.Text] -> T.Text
wrapAndEscapeDouble = wrapParens . csv . map wrapEscapeDouble

unwrapDoubleQuotes :: T.Text -> T.Text
unwrapDoubleQuotes = T.dropAround (== '"')

escapeSingleQuotes :: T.Text -> T.Text
escapeSingleQuotes = T.replace "\'" "\'\'"

escapeDoubleQuotes :: T.Text -> T.Text
escapeDoubleQuotes = T.replace "\"" "\\\""

-- PostgreSQL quoted identifiers use doubled quotes, not backslash escapes.
escapeIdentifierQuotes :: T.Text -> T.Text
escapeIdentifierQuotes = T.replace "\"" "\"\""

escapeQuotes :: T.Text -> T.Text
escapeQuotes = escapeSingleQuotes . escapeDoubleQuotes

escapeQuestionMarks :: T.Text -> T.Text
escapeQuestionMarks = T.replace "?" "??"

-- | A code collection's creator is chosen by whoever deploys it and ends up in
-- table names, view definitions and SQL literals. Every character outside
-- [A-Za-z0-9_.] becomes ~XX, the hex of each of its UTF-8 bytes, and the empty
-- creator becomes "~". The result cannot break out of the quoting around it,
-- no two creators share it, and as "-" (which separates the parts of a table
-- name) and "@" (which starts history@ and indexed@ names) are escaped, no
-- creator can produce another creator's table names.
encodeCreator :: T.Text -> T.Text
encodeCreator creator
  | T.null creator = "~"
  | otherwise = T.concatMap escape creator
  where
    escape c
      | isAscii c && (isAlphaNum c || c == '_' || c == '.') = T.singleton c
      | otherwise = T.concat ["~" <> T.pack (printf "%02X" b) | b <- B.unpack (TE.encodeUtf8 (T.singleton c))]

escapeUnderscores :: T.Text -> T.Text
escapeUnderscores = T.replace "_" "\\_"

tableSeparator :: T.Text
tableSeparator = "-"

tableNameToText :: TableName -> T.Text
tableNameToText (IndexTableName c n) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
   in prefix <> n
tableNameToText (CollectionTableName c n m) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
      contractAndCollection = n <> "-" <> m
   in prefix <> contractAndCollection
tableNameToText (HistoryTableName c n) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
   in "history@" <> prefix <> n
tableNameToText (EventTableName c n e) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
      contractAndEvent = n <> tableSeparator <> e
   in prefix <> contractAndEvent
tableNameToText (EventCollectionTableName c n e m) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
      contractEventAndCollection = n <> tableSeparator <> e <> tableSeparator <> m
   in prefix <> contractEventAndCollection
tableNameToText (AbstractTableName c n) =
  let prefix
        | T.null c = ""
        | otherwise = c <> tableSeparator
   in prefix <> n

indexedEventTableName :: TableName -> TableName
indexedEventTableName (EventTableName c n e) = EventTableName ("indexed@" <> c) n e
indexedEventTableName tn = tn

tableShortName :: TableName -> T.Text
tableShortName (IndexTableName _ n) = n
tableShortName (CollectionTableName _ n m) = n <> "-" <> m
tableShortName (HistoryTableName _ n) = "history@" <> n
tableShortName (EventTableName _ n e) = n <> "-" <> e
tableShortName (EventCollectionTableName _ n e m) = n <> "-" <> e <> "-" <> m
tableShortName (AbstractTableName _ n) = n

-- discard app if org is null
constructTableNameParameters :: Text -> Text -> (Text, Text)
constructTableNameParameters crtr contract
  | T.null crtr = ("", contract)
  | otherwise = (crtr, contract)

historyTableName :: Text -> Text -> TableName
historyTableName creator n = uncurry HistoryTableName $ constructTableNameParameters creator n

indexTableName :: Text -> Text -> TableName
indexTableName creator n = uncurry IndexTableName $ constructTableNameParameters creator n

collectionTableName :: Text -> Text -> Text -> TableName
collectionTableName creator n m =
  let (c', n') = constructTableNameParameters creator n
   in CollectionTableName c' n' m

eventTableName :: Text -> Text -> Text -> TableName
eventTableName creator n e =
  let (c', n') = constructTableNameParameters creator n
   in EventTableName c' n' e

eventCollectionTableName :: Text -> Text -> Text -> Text -> TableName
eventCollectionTableName creator n e m =
  let (c', n') = constructTableNameParameters creator n
   in EventCollectionTableName c' n' e m

uncurry3 :: (a -> b -> c -> d) -> (a, b, c) -> d
uncurry3 f (x, y, z) = f x y z

tableNameCreator :: TableName -> T.Text
tableNameCreator (IndexTableName c _) = c
tableNameCreator (CollectionTableName c _ _) = c
tableNameCreator (HistoryTableName c _) = c
tableNameCreator (EventTableName c _ _) = c
tableNameCreator (EventCollectionTableName c _ _ _) = c
tableNameCreator (AbstractTableName c _) = c

tableNameContractName :: TableName -> T.Text
tableNameContractName (IndexTableName _ n) = n
tableNameContractName (CollectionTableName _ n _) = n
tableNameContractName (HistoryTableName _ n) = n
tableNameContractName (EventTableName _ n _) = n
tableNameContractName (EventCollectionTableName _ n _ _) = n
tableNameContractName (AbstractTableName _ n) = n

tableNameCollectionName :: TableName -> T.Text
tableNameCollectionName (CollectionTableName _ _ c) = c
tableNameCollectionName (EventCollectionTableName _ _ _ c) = c
tableNameCollectionName _ = ""

tableNameEventName :: TableName -> T.Text
tableNameEventName (EventTableName _ _ e) = e
tableNameEventName (EventCollectionTableName _ _ e _) = e
tableNameEventName _ = ""

-- | The relation's name. Postgres cuts identifiers at 63 bytes, so two long
-- names could share one relation: a longer name keeps a prefix of at most 45
-- bytes and gets "~~" and 16 hex digits of the hash of the whole name. No
-- other name contains "~~".
tableNameToTextPostgres :: TableName -> T.Text
tableNameToTextPostgres tn
  | B.length (TE.encodeUtf8 name) <= 63 = name
  | otherwise = prefixWithin 45 (T.unpack name) <> "~~" <> T.pack (take 16 . keccak256ToHex . hash $ TE.encodeUtf8 name)
  where
    name = tableNameToText tn
    prefixWithin n (c : cs)
      | w <= n = T.cons c (prefixWithin (n - w) cs)
      where
        w = B.length (TE.encodeUtf8 (T.singleton c))
    prefixWithin _ _ = ""

tableNameToSingleQuoteText :: TableName -> T.Text
tableNameToSingleQuoteText = wrapEscapeSingleQ . tableNameToTextPostgres

tableNameToDoubleQuoteText :: TableName -> T.Text
tableNameToDoubleQuoteText = wrapEscapeDouble . tableNameToTextPostgres

textToDoubleQuoteText :: T.Text -> T.Text
textToDoubleQuoteText = wrapEscapeDouble

-- A generated SQL body may itself contain a dollar-quote delimiter.
-- Pick one absent from the body rather than relying on a fixed $$ tag.
dollarQuote :: T.Text -> T.Text
dollarQuote body = go (0 :: Int)
  where
    go n =
      let delimiter = "$slipstream_" <> tshow n <> "$"
       in if delimiter `T.isInfixOf` body
            then go (n + 1)
            else delimiter <> body <> delimiter

aesonHelper :: Map.Map T.Text T.Text -> Map.Map Aeson.Key Aeson.Value
aesonHelper m = Map.fromList $ map (\(x, y) -> (AesonKey.fromText x, Aeson.toJSON y)) (Map.toList m)

newtype MapWrapper = MapWrapper (Map.Map Aeson.Key Aeson.Value)

instance Aeson.ToJSON MapWrapper where
  toJSON (MapWrapper m) = Aeson.object (map (\(k, v) -> k Aeson..= v) (Map.toList m))
