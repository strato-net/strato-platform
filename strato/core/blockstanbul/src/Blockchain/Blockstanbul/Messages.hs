{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeSynonymInstances #-}
{-# OPTIONS_GHC -fno-warn-orphans #-}

module Blockchain.Blockstanbul.Messages where

import BlockApps.Logging
import Blockchain.Data.Block
import Blockchain.Data.BlockHeader
import Blockchain.Data.RLP
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Class (blockHash)
import Blockchain.Strato.Model.ExtendedWord
import Blockchain.Strato.Model.Keccak256
import Blockchain.Strato.Model.Secp256k1
import Blockchain.Strato.Model.Validator
import Control.DeepSeq
import Control.Lens
import Control.Monad (liftM2)
import qualified Data.Aeson as Ae
import Data.Binary
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as LB
import Data.Data
import Data.Default
import Data.Text
import GHC.Generics
import Test.QuickCheck
import Test.QuickCheck.Arbitrary.Generic
import qualified Text.Colors as CL
import Text.Format
import Text.Printf

type ValidatorRestriction = Bool

type RoundNumber = Word256

type SequenceNumber = Word256

data View = View
  { _round :: RoundNumber,
    _sequence :: SequenceNumber
  }
  deriving (Eq, Show, Generic, Binary, NFData, Data)

-- Sequence-major: a later height is always a later view, whatever the round.
-- (Rounds restart at 0 on every height once stake-weighted selection is active.)
instance Ord View where
  compare (View r1 s1) (View r2 s2) = compare (s1, r1) (s2, r2)

makeLenses ''View

instance Ae.ToJSON View where
  toJSON View {..} = Ae.object ["round" Ae..= _round, "sequence" Ae..= _sequence]

instance Ae.FromJSON View where
  parseJSON = Ae.withObject "View" $ \v -> liftM2 View (v Ae..: "round") (v Ae..: "sequence")

instance Format View where
  format (View r s) = printf "View (round = %d, sequence = %d)" r s

data MsgAuth = MsgAuth
  { sender :: Address,
    signature :: Signature
  }
  deriving (Eq, Show, Generic, Binary, NFData, Data)

data TrustedMessage
  = Preprepare View Block
  | Prepare View Keccak256
  | Commit View Keccak256 Signature
  | RoundChange {roundchangeView :: View, roundchangeNonce :: Word256}
  deriving (Eq, Show, Generic, Binary, NFData)

instance Format TrustedMessage where
  format (Preprepare v theBlock) = CL.blue "PRE_PREPARE " ++ format v ++ " " ++ format (blockHash theBlock)
  format (Prepare v theSHA) = CL.blue "PREPARE " ++ format v ++ " " ++ format theSHA
  format (Commit v theSHA _) = CL.blue "COMMIT " ++ format v ++ " " ++ format theSHA
  format (RoundChange v n) = CL.blue "ROUNDCHANGE " ++ format v ++ " " ++ show n

data MessageKind = PreprepareK | PrepareK | CommitK | RoundChangeK deriving (Eq, Show, Enum, Generic)

categorize :: TrustedMessage -> MessageKind
categorize = \case
  Preprepare {} -> PreprepareK
  Prepare {} -> PrepareK
  Commit {} -> CommitK
  RoundChange {} -> RoundChangeK

data WireMessage = WireMessage
  { _msgAuth :: MsgAuth,
    _message :: TrustedMessage
  }
  deriving (Eq, Show, Generic, Binary, NFData)

makeLenses ''WireMessage

-- TODO: Allow changing blockstanbul admins without a restart
data ForcedConfigChange = ForcedRound RoundNumber
                        | ForcedSequence SequenceNumber
  deriving (Eq, Show, Generic, Binary, NFData, Data)

instance Format ForcedConfigChange where
  format = show

data ForcedValidatorChange = ForcedValidator ValidatorRestriction
  deriving (Eq, Show, Generic, Binary, NFData, Data)

instance Format ForcedValidatorChange where
  format = show

data PreprepareDecision = AcceptPreprepare Keccak256 | RejectPreprepare
  deriving (Eq, Show, Generic, Binary, NFData, Data)

instance Format PreprepareDecision where
  format (AcceptPreprepare h) = "AcceptPreprepare " <> format h
  format dec = show dec

blockstanbulSender :: WireMessage -> Address
blockstanbulSender (WireMessage a _) = sender a

instance Arbitrary MsgAuth where
  arbitrary = genericArbitrary

instance Arbitrary View where
  arbitrary = genericArbitrary

instance Arbitrary ForcedConfigChange where
  arbitrary = genericArbitrary

instance Arbitrary ForcedValidatorChange where
  arbitrary = genericArbitrary

instance Arbitrary PreprepareDecision where
  arbitrary = genericArbitrary

instance Format WireMessage where
  format (WireMessage (MsgAuth s _) msg) = format msg ++ " " ++ format s

preprepareCode, prepareCode, commitCode, roundchangeCode :: Integer
preprepareCode = 0
prepareCode = 1
commitCode = 2
roundchangeCode = 3

data InEvent
  = IMsg {iAuth :: MsgAuth, iMessage :: TrustedMessage}
  | Timeout View
  | UnannouncedBlock Block
  | PreviousBlock Block
  | PreprepareResponse PreprepareDecision
  | ForcedConfigChange ForcedConfigChange
  | ValidatorBehaviorChange ForcedValidatorChange
  | ValidatorChange Validator Bool
  deriving (Eq, Show)

instance Format InEvent where
  format (IMsg (MsgAuth s _) msg) = "IMsg " ++ format msg ++ " " ++ format s
  format (Timeout v) = "Timeout " ++ format v
  format (UnannouncedBlock blk) = "UnannouncedBlock " ++ format (blockHash blk)
  format (PreprepareResponse rspns) = "Preprepare Response " ++ format rspns
  format (PreviousBlock blk) = "PreviousBlock " ++ format (blockHash blk)
  format (ForcedConfigChange cc) = "ForcedConfigChange " ++ format cc
  format (ValidatorBehaviorChange theBool) = "ValidatorBehaviorChange " ++ format theBool
  format (ValidatorChange val theBool) = "ValidatorChange " ++ format val ++ if theBool then " added" else " removed"

data OutEvent
  = OMsg {oAuth :: MsgAuth, oMessage :: TrustedMessage}
  | ToCommit Block
  | FailedHistoric Block
  | ResetTimer View
  | -- Announce that the global consensus is ahead of us by
    -- some number of blocks, and hope that a higher power
    -- will erase the gap with PreviousBlocks.
    GapFound {have :: Integer, require :: Integer, peer :: Address}
  | LeadFound {weHave :: Integer, theyHave :: Integer, peer :: Address}
  | RunPreprepare Block
  | -- Whether this node is the proposer for the view just entered; the VM
    -- builds candidate blocks only while it is.
    ProposerStatus Bool
  deriving (Eq, Show, Generic)

type EOutEvent = Either OutEvent OutEvent

fromE :: Either a a -> a
fromE = either id id

instance Format OutEvent where
  format (OMsg (MsgAuth s _) msg) = "OMsg " ++ format msg ++ " " ++ format s
  format (ToCommit blk) = "ToCommit " ++ format (blockHash blk)
  format (FailedHistoric blk) = "FailedHistoric " ++ format (blockHash blk)
  format (ResetTimer v) = "ResetTimer " ++ format v
  format (GapFound we they p) = "GapFound " ++ show (we, they, p)
  format (LeadFound we they p) = "LeadFound " ++ show (we, they, p)
  format (RunPreprepare blk) = "RunPreprepare " ++ format (blockHash blk)
  format (ProposerStatus p) = "ProposerStatus " ++ show p

blkNum :: Block -> String
blkNum = show . number . blockBlockData

shortFormat :: WireMessage -> String
shortFormat (WireMessage (MsgAuth s _) (Preprepare v blk)) =
  CL.blue "PRE_PREPARE " ++ format v ++ " " ++ format s ++ " #" ++ blkNum blk
shortFormat wm = format wm

inShortLog :: MonadLogger m => Text -> InEvent -> m ()
inShortLog loc iev = $logDebugS loc . pack $
  case iev of
    IMsg a m -> shortFormat $ WireMessage a m
    Timeout v -> CL.blue "TIMEOUT " ++ format v
    UnannouncedBlock blk -> CL.blue "UNANNOUNCED_BLOCK " ++ blkNum blk
    PreprepareResponse rspns -> CL.blue "PRE_PREPARE_RESPONSE " ++ format rspns
    PreviousBlock blk -> CL.blue "PREVIOUS_BLOCK " ++ blkNum blk
    ForcedConfigChange cc -> CL.blue "FORCED_CONFIG_CHANGE " ++ format cc
    ValidatorBehaviorChange vc -> CL.blue "VALIDATOR_BEHAVIOR_CHANGE " ++ show vc
    ValidatorChange val dir -> CL.blue "VALIDATOR_CHANGE " ++ format val ++ if dir then " ADDED" else " REMOVED"

outShortLog :: MonadLogger m => Text -> EOutEvent -> m ()
outShortLog loc eoev = do
  let prefix = either (const $ CL.red "GOSSIP ") (const "") eoev
  $logDebugS loc . pack $
    case fromE eoev of
      OMsg a m -> shortFormat $ WireMessage a m
      ToCommit blk -> prefix ++ CL.blue "TO_COMMIT " ++ blkNum blk
      FailedHistoric blk -> prefix ++ CL.blue "FAILED_HISTORIC " ++ blkNum blk
      ResetTimer v -> prefix ++ CL.blue "RESET_TIMER " ++ format v
      GapFound h r p -> prefix ++ CL.blue "GAP_FOUND " ++ format p ++ " " ++ show h ++ " " ++ show r
      LeadFound h r p -> prefix ++ CL.blue "LEAD_FOUND " ++ format p ++ " " ++ show h ++ " " ++ show r
      RunPreprepare blk -> prefix ++ CL.blue "RUN_PRE_PREPARE " ++ format (blockHash blk)
      ProposerStatus p -> prefix ++ CL.blue "PROPOSER_STATUS " ++ show p

instance NFData OutEvent

messageView :: TrustedMessage -> View
messageView = \case
  Preprepare v _ -> v
  Prepare v _ -> v
  Commit v _ _ -> v
  RoundChange v _ -> v

-- | What a validator signs to authenticate a consensus message on the given
-- network: a digest of the network, the message type, the view and the payload,
-- so a signature is good for one message in one view on one network.
--
-- A PREPREPARE's payload is the block hash, which covers the header and through
-- it the proposer seal. The body is tied to that header when the message is
-- authorized (bodyMatchesHeader in Authentication). A COMMIT's seal is left out
-- because it is checked on its own against the same sender.
getHash :: Integer -> TrustedMessage -> B.ByteString
getHash chainId tm
  | toInteger (_sequence $ messageView tm) + 1 >= wholeMessageSigningBlock chainId =
      keccak256ToByteString . hash . rlpSerialize . RLPArray $
        RLPString "blockstanbul" : rlpEncode chainId : messageFields tm
  | otherwise = legacyHash tm

-- | A message's type, view and payload: what 'getHash' signs besides the network.
messageFields :: TrustedMessage -> [RLPObject]
messageFields = \case
  Preprepare v blk -> [rlpEncode preprepareCode, rlpEncode v, rlpEncode (blockHash blk)]
  Prepare v di -> [rlpEncode prepareCode, rlpEncode v, rlpEncode di]
  Commit v di _ -> [rlpEncode commitCode, rlpEncode v, rlpEncode di]
  RoundChange v n -> [rlpEncode roundchangeCode, rlpEncode v, rlpEncode n]

-- | Names a validator's message by what it says (sender, type, view and
-- payload), not by how it is encoded: copies that differ only in what the
-- signature leaves out are the same message.
wireMessageId :: WireMessage -> Keccak256
wireMessageId (WireMessage (MsgAuth s _) tm) = hash . rlpSerialize . RLPArray $ rlpEncode s : messageFields tm

-- | What was signed before 'wholeMessageSigningBlock': the block hash alone for
-- PREPREPARE, PREPARE and COMMIT, and one constant for every ROUNDCHANGE. Neither
-- covers the view or the message type, so a signature seen once could be attached
-- to other messages: any validator's ROUNDCHANGE to a vote for any round, a
-- PREPARE to a PREPREPARE or to another round's PREPARE.
legacyHash :: TrustedMessage -> B.ByteString
legacyHash = \case
  (Preprepare _ blk) -> keccak256ToByteString . blockHash $ blk
  (Prepare _ di) -> keccak256ToByteString di
  (Commit _ di _) -> keccak256ToByteString di
  (RoundChange _ _) -> keccak256ToByteString $ hash "TODO(tim): this signature is predictable"

-- | First block whose consensus messages are signed with 'getHash''s digest rather
-- than 'legacyHash'. Message signatures are not kept in blocks, so nothing is ever
-- replayed against this, but validators that sign differently cannot authenticate
-- each other: a network whose nodes are upgraded one by one needs a height by
-- which every validator runs the new scheme. Keyed by network id; any other
-- network signs whole messages from genesis.
wholeMessageSigningBlock :: Integer -> Integer
wholeMessageSigningBlock chainId
  | chainId == 33056204878082667 = 1000000 -- upquark
  | chainId == 114784819836269 = 1000000 -- helium
  | otherwise = 0

instance RLPSerializable View where
  rlpEncode (View r s) = RLPArray [rlpEncode r, rlpEncode s]
  rlpDecode (RLPArray [rlpr, rlps]) = View (rlpDecode rlpr) (rlpDecode rlps)
  rlpDecode x = error $ "cannot rlpDecode value as as View: " ++ show x

instance RLPSerializable WireMessage where
  rlpEncode (WireMessage (MsgAuth addr sig) (Preprepare vw blk)) =
    RLPArray
      [ rlpEncode preprepareCode,
        RLPString . rlpSerialize . RLPArray $
          [ rlpEncode vw,
            rlpEncode blk
          ],
        rlpEncode addr,
        rlpEncode sig,
        RLPString ""
      ]
  rlpEncode (WireMessage (MsgAuth addr sig) (Prepare vw digest)) =
    RLPArray
      [ rlpEncode prepareCode,
        RLPString . rlpSerialize . RLPArray $
          [ rlpEncode vw,
            rlpEncode digest
          ],
        rlpEncode addr,
        rlpEncode sig,
        RLPString ""
      ]
  rlpEncode (WireMessage (MsgAuth addr sig) (Commit vw digest seal)) =
    RLPArray
      [ rlpEncode commitCode,
        RLPString . rlpSerialize . RLPArray $
          [ rlpEncode vw,
            rlpEncode digest
          ],
        rlpEncode addr,
        rlpEncode sig,
        rlpEncode seal
      ]
  rlpEncode (WireMessage (MsgAuth addr sig) (RoundChange vw n)) =
    RLPArray
      [ rlpEncode roundchangeCode,
        RLPString . rlpSerialize . RLPArray $
          [ rlpEncode vw,
            rlpEncode n
          ],
        rlpEncode addr,
        rlpEncode sig,
        RLPString ""
      ]
  rlpDecode (RLPArray [code, RLPString payload, addr, sig, seals]) =
    let auth = MsgAuth (rlpDecode addr) (rlpDecode sig)
        body = rlpDeserialize payload
     in WireMessage auth $
          case (rlpDecode code :: Integer) of
            0 ->
              case body of
                RLPArray [vw, blk] -> Preprepare (rlpDecode vw) (rlpDecode blk)
                _ -> error $ "invalid rlp payload for preprepare: " ++ show body
            1 ->
              case body of
                RLPArray [vw, digest] -> Prepare (rlpDecode vw) (rlpDecode digest)
                _ -> error $ "invalid rlp payload for preprepare: " ++ show body
            2 ->
              case body of
                RLPArray [vw, digest] -> Commit (rlpDecode vw) (rlpDecode digest) (rlpDecode seals)
                _ -> error $ "invalid rlp payload for commit: " ++ show body
            3 ->
              case body of
                RLPArray [vw, n] -> RoundChange (rlpDecode vw) (rlpDecode n)
                _ -> error $ "invalid rlp payload for roundchange: " ++ show body
            _ -> error $ "invalid code for blockstanbul message: " ++ show code
  rlpDecode x = error $ "invalid rlp for blockstanbul message: " ++ show x

-- While it is of course possible to rlpEncode inevents and rlpdecode
-- outevents (they are isomorphic on the parts that can be encoded),
-- the intent is that if you are trying to encode an InEvent you
-- have made a mistake.
instance RLPSerializable InEvent where
  rlpEncode _ = error "cannot rlpencode InEvents"
  rlpDecode x =
    let WireMessage a m = rlpDecode x
     in IMsg a m

instance RLPSerializable OutEvent where
  rlpDecode _ = error "cannot rlpdecode OutEvents"
  rlpEncode (OMsg a m) = rlpEncode (WireMessage a m)
  rlpEncode x = error $ "cannot rlpencode non-message OutEvent: " ++ show x

data AuthResult = AuthSuccess | AuthFailure String deriving (Show, Eq)

data Checkpoint = Checkpoint
  { checkpointView :: View,
    checkpointValidators :: [Validator],
    -- | Hash of the last committed block (the seed for proposer selection).
    checkpointParentHash :: Maybe Keccak256,
    -- | Stake weights in force for the next block.
    checkpointStakes :: [(Validator, Integer)],
    -- | PBFT round of the last committed block (the round the next height starts at).
    checkpointLastRound :: Integer
  }
  deriving (Show, Eq, Generic, NFData, Ae.ToJSON, Ae.FromJSON, Data)

instance Binary Checkpoint where

instance Default Checkpoint where
  def = Checkpoint (View 0 0) [] Nothing [] 0

instance Arbitrary Checkpoint where
  arbitrary = genericArbitrary

-- JSON was chosen to allow manual inspection and override during outages
encodeCheckpoint :: Checkpoint -> B.ByteString
encodeCheckpoint = LB.toStrict . Ae.encode

decodeCheckpoint :: B.ByteString -> Either String Checkpoint
decodeCheckpoint = Ae.eitherDecode . LB.fromStrict
