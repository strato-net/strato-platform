{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeOperators #-}
{-# OPTIONS_GHC -fno-warn-orphans #-}

module Blockchain.Blockstanbul.EventLoop where

import BlockApps.Crossmon
import BlockApps.Logging
import Blockchain.Blockstanbul.Authentication
import Blockchain.Blockstanbul.Messages
import Blockchain.Blockstanbul.Metrics
import Blockchain.Blockstanbul.Options (flags_test_mode_bypass_blockstanbul)
import Blockchain.Blockstanbul.StateMachine
import Blockchain.Data.Block
import Blockchain.Data.BlockHeader
import Blockchain.Strato.Model.Address
import Blockchain.Strato.Model.Class (blockHash, blockHeader, blockHeaderBlockNumber, blockHeaderVersion)
import SolidVM.Model.Delta (applyStakeDelta)
import Blockchain.Strato.Model.ExtendedWord
import Blockchain.Strato.Model.Keccak256
import Blockchain.Strato.Model.ProposerSelection
import Blockchain.Strato.Model.Validator
import Conduit
import Control.Lens hiding (view)
import Control.Monad hiding (sequence)
import Control.Monad.Composable.Vault
import Control.Monad.Extra (whenM)
import Control.Monad.State.Strict
import Control.Monad.Trans.Except
import Crypto.Random.Entropy (getEntropy)
import Data.List
import qualified Data.Map.Strict as M
import Data.Maybe
import qualified Data.Set as S
import qualified Data.Text as T
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import Prometheus
import System.Exit
import Text.Format
import Text.Printf
import Text.ShortDescription
import Prelude hiding (round, sequence)

yieldL :: Monad m => b -> ConduitM a (Either b c) m ()
yieldL = yield . Left

yieldR :: Monad m => c -> ConduitM a (Either b c) m ()
yieldR = yield . Right

yieldManyR :: Monad m => [c] -> ConduitM a (Either b c) m ()
yieldManyR = yieldMany . map Right

authorize :: (StateMachineM m) => InEvent -> ExceptT String m ()
authorize = \case
  IMsg (MsgAuth cm _) _ -> do
    ret <- uses validators $ S.member (Validator cm)
    unless ret $ do
      let reason = "Rejecting message; sender not a validator: " ++ show cm
      $logWarnS "blockstanbul/auth" . T.pack $ reason
      throwE reason
  _ -> return ()

isAuthorized :: StateMachineM m => InEvent -> m AuthResult
isAuthorized iev = fmap (either AuthFailure (const AuthSuccess)) . runExceptT $ do
  doAuthn <- use productionAuth
  authenticated <- flip authenticate iev =<< use chainId
  let raiseInProd reason = when doAuthn $ do
        $logWarnS "blockstanbul/auth" . T.pack $ reason
        throwE reason --debug statement?
  unless authenticated $ do
    raiseInProd $ "Rejecting inevent; message failed authentication: " ++ show iev
  authorize iev
  case iev of -- cases of valid and non valid input (for approval of messages and tx's?)
  -- TODO(tim): RoundChange a Preprepare correctly signed by the proposer,
  -- but with incorrect extraData.
    IMsg _ (Preprepare _ pp) -> do
      -- Dropped here, before it can become the round's proposal: the sender did
      -- not sign this body, and its real PREPREPARE must still be acceptable.
      unless (bodyMatchesHeader pp) $
        raiseInProd "Rejecting Preprepare; transactions or uncles do not match the block header"
      valSet <- use validators -- this is _validators from bloctanbul context?
      let mSignatory = verifyProposerSeal pp =<< getProposerSeal pp -- same convention getProposerSeal :: Block -> Maybe Signature
      case mSignatory of
        Nothing -> raiseInProd "Rejecting Preprepare; proposer seal could not be verified"
        Just signatory -> do
          let signerExists = Validator signatory `S.member` valSet
          unless signerExists $
            raiseInProd $
              "Rejecting Preprepare; signer " ++ formatAddressWithoutColor signatory
                ++ " is not a known validator"
    IMsg (MsgAuth addr _) (Commit _ di seal) -> do
      csOrError <- runExceptT $ verifyCommitmentSeal di seal
      case csOrError of
        Left _ -> raiseInProd $ "Rejecting Commit; signature could not be recovered"
        Right signatory -> do
          unless (signatory == addr) . raiseInProd $ "Rejecting Commit; bad seal"
    _ -> return () -- No specific auth for any other messages

-- I need to change most of the authentication.hs file becase it either uses block -> address or address -> signature

assertChainConsistency :: Word256 -> Maybe Keccak256 -> Block -> Either T.Text ()
assertChainConsistency seqNo wantParent blk = do
  let blkData = blockBlockData blk
      blkNo = fromIntegral . number $ blkData
      gotParent = parentHash blkData
  unless (seqNo + 1 == blkNo)
    . Left
    . T.pack
    $ printf "Rejecting block; block #%d is not required #%d" blkNo (seqNo + 1)
  when (isJust wantParent && wantParent /= Just gotParent)
    . Left
    . T.pack
    $ "Rejecting block; parent hash " ++ format gotParent ++ " is not required "
      ++ format (fromMaybe (error "assertChainConsistency") wantParent)
  Right ()

-- | Refuse to vote for a proposal whose header timestamp runs more than
-- @maxDrift@ ahead of this node's clock. @block.timestamp@ is whatever the
-- proposer wrote, so without this a single validator could warp every
-- time-dependent contract forward by stamping a far-future block.
--
-- Vote-time only: it must never run on a committed block, or replay and sync
-- would depend on the local clock and nodes would diverge on old history.
-- That is why it is here and not in the VM's verifyBlock, and why it needs no
-- fork height. It is also independent of staking: it composes with
-- 'checkProposalHeader' rather than living inside it, whose first guard is a
-- no-op before staking activates. Pure so it can be tested; the caller
-- supplies the clock.
--
-- There is no lower bound. A stamp before the parent's is rejected
-- deterministically by the VM during the pre-prepare replay
-- (checkTimestampMonotonic), and a bound against the local clock would fire on
-- nodes whose own clock is behind. A rejected proposal triggers an immediate
-- round change, so a false positive costs one round, not roundPeriodS.
checkProposalTimestamp :: NominalDiffTime -> UTCTime -> Block -> Either T.Text ()
checkProposalTimestamp maxDrift now pp
  | drift <= maxDrift = Right ()
  | otherwise =
      Left . T.pack $
        "Rejecting proposal; header timestamp " ++ show stamp ++ " is " ++ show drift
          ++ " ahead of the local clock (max " ++ show maxDrift ++ ")"
  where
    stamp = timestamp (blockBlockData pp)
    drift = diffUTCTime stamp now

hasSameHash :: (StateMachineM m) => Keccak256 -> m Bool
hasSameHash di = uses proposal $ maybe False ((== di) . blockHash)

-- | Lock on the proposal on the table and COMMIT it, once more than two thirds
-- of the weight has prepared it and this node's VM has accepted it, whichever
-- comes last. A PREPARE quorum alone is not enough: without the VM's answer the
-- node would seal a block it never checked, and might yet reject.
commitIfPrepared :: StateMachineM m => View -> Keccak256 -> ConduitM InEvent EOutEvent m ()
commitIfPrepared v di = do
  ps <- use prepared
  weights <- gets currentVoteWeights
  let quorum = hasSupermajority weights . M.keysSet . M.filter (== di) $ ps
  sameHash <- hasSameHash di
  accepted <- use vmAccepted
  hasSent <- use hasPrepared
  when (quorum && sameHash && accepted && not hasSent) $ do
    hasPrepared .= True
    setLock
    seal <- commitmentSeal di
    whenM mayVote $ do
      msg <- signMessage (Commit v di seal)
      yieldR msg

createRoundChangeMessage :: MonadIO m => View -> m TrustedMessage
createRoundChangeMessage vw = do
  nonce' <- bytesToWord256 <$> liftIO (getEntropy 32)
  pure $ RoundChange vw nonce'

-- Originate consensus messages only when this node is configured to vote
-- and is actually in the current validator set. validatorBehavior is the
-- kill switch; membership is the real gate. RPC nodes with the default
-- validatorBehavior=true must not vote.
mayVote :: StateMachineM m => m Bool
mayVote = do
  valB <- use validatorBehavior
  self <- use selfAddr
  vals <- use validators
  pure $ case self of
    Just addr | valB && Validator addr `S.member` vals -> True
    _ -> False

roundChange :: (StateMachineM m) => ConduitM InEvent EOutEvent m ()
roundChange = do
  v <- use view
  already <- use pendingRound
  -- A round joined on a minority of votes can be past this view's next one.
  -- Keep retrying that round rather than falling back to a lower one.
  let target = max (_round v + 1) (fromMaybe 0 already)
  pendingRound .= Just target
  -- One signed ROUNDCHANGE per target round. Retransmitting with a new
  -- nonce breaks P2P rlpHash dedup and is what produced the floods.
  whenM mayVote $ do
    sent <- use sentRoundChange
    case sent of
      -- Re-send the same signed bytes: P2P forwards them only to peers that
      -- never got them, so a vote lost to a dropped link still arrives.
      Just msg@(OMsg _ RoundChange {roundchangeView = rv}) | _round rv == target -> yieldR msg
      _ -> do
        rawMsg <- createRoundChangeMessage (v & round .~ target)
        msg <- signMessage rawMsg
        sentRoundChange ?= msg
        yieldR msg

-- | Stamp the consensus data this node is responsible for (the validator set,
-- and — once staking is active — the round and the stake weights in force) and
-- seal the block as its proposer.
stampAndSeal :: StateMachineM m => Block -> m Block
stampAndSeal blk = do
  vs <- use validators
  st <- use stakes
  v <- use view
  active <- gets stakingActiveNow
  let stampHeader h
        | active = setBlockStakes (M.toAscList st) $ setBlockRound (fromIntegral $ _round v) h
        | otherwise = h
      unsealed = addValidators (S.toList vs) $ scrubConsensus blk
      stamped = unsealed {blockBlockData = stampHeader (blockBlockData unsealed)}
  pseal <- proposerSeal stamped
  pure $ addProposerSeal pseal stamped

-- | Consensus checks on a proposed block's header that only apply once staking
-- is active: it must be a version-3 header whose round lies between the parent's
-- round and the proposing view's round (rounds persist across heights), whose
-- validator set and stake weights match ours, and whose seal was produced by
-- the proposer selected for that round.
checkProposalHeader :: BlockstanbulContext -> View -> Block -> Either T.Text ()
checkProposalHeader ctx v' pp
  | not (stakingActiveNow ctx) = Right ()
  | blockHeaderVersion hdr /= 3 =
      Left . T.pack $ printf "Rejecting proposal; block header version %d, expected 3" (blockHeaderVersion hdr)
  | hr > fromIntegral (_round v') =
      Left . T.pack $ printf "Rejecting proposal; header round %d is ahead of view round %d" hr (toInteger $ _round v')
  | hr < _lastRound ctx =
      Left . T.pack $ printf "Rejecting proposal; header round %d is behind the parent's round %d" hr (_lastRound ctx)
  | S.fromList (getBlockValidators hdr) /= _validators ctx =
      Left "Rejecting proposal; block validator set does not match ours"
  | M.fromList (getBlockStakes hdr) /= _stakes ctx =
      Left "Rejecting proposal; block stake weights do not match ours"
  | Just expected /= mSigner =
      Left . T.pack $ "Rejecting proposal; seal signer " ++ maybe "<none>" format mSigner
        ++ " is not the proposer selected for round " ++ show hr ++ ": " ++ format expected
  | otherwise = Right ()
  where
    hdr = blockBlockData pp
    hr = getBlockRound hdr
    mSigner = Validator <$> (verifyProposerSeal pp =<< getProposerSeal pp)
    expected = selectProposer (_chainId ctx) (nextHeight ctx) (_validators ctx) (_stakes ctx) (_lastRound ctx) hr

nextRound :: (StateMachineM m) => NextType -> ConduitM InEvent EOutEvent m ()
nextRound nt = do
  case nt of
    Sequence s -> view . sequence .= s
    Round r -> view . round .= r
  -- The timer is keyed by view, so it must be re-armed at every new height as
  -- well as at every new round (rounds persist across heights and only advance
  -- on timeouts).
  use view >>= yieldR . ResetTimer
  use view >>= recordView
  vals <- use validators
  $logDebugS "nextRound/validators" . T.pack $ shortDescription (S.toList vals)
  thisR <- use $ view . round
  when (S.null vals) . liftIO $
    die "All participants voted out, consensus is stuck."
  leader <- gets computeLeader
  proposer .= leader
  proposal .= Nothing
  self <- use selfAddr
  canVote <- mayVote
  let isLeader = Just leader == fmap Validator self
  -- Only the proposer for this view builds a candidate block; every other
  -- node's VM skips that speculative execution.
  yieldR $ ProposerStatus (canVote && isLeader)
  when canVote $
    when isLeader $ do
      lock <- use blockLock
      v <- use view
      case lock of
        Nothing -> use myBlock >>= \case
          Just myBlk | blockHeaderBlockNumber (blockHeader myBlk) == fromIntegral (v ^. sequence) + 1 -> do
            -- our candidate was sealed for an earlier round; restamp and reseal it
            blk <- lift $ stampAndSeal myBlk
            myBlock ?= blk
            msg <- signMessage (Preprepare v blk)
            yieldR msg
          _ -> pure ()
        Just lb -> do
          -- a locked block is re-proposed unchanged (its hash must not change)
          msg <- signMessage (Preprepare v lb)
          yieldR msg

  prepared .= M.empty
  committed .= M.empty
  -- Round-change votes are scoped to a single height. Within a height, drop only the
  -- rounds now behind us and keep votes for a still-higher pending round. On a height
  -- change, clear them all: 'roundChanged' holds only the voters, not the height they
  -- voted at, so a vote cast for the height just left would otherwise count toward a
  -- round change at the next one, where one stale vote plus one fresh vote could cross
  -- the threshold the set never actually met.
  case nt of
    Round _ -> do
      roundChanged %= M.dropWhileAntitone (<= thisR)
      catchUpVotes %= M.dropWhileAntitone (<= thisR)
    Sequence _ -> do
      roundChanged .= M.empty
      catchUpVotes .= M.empty

  hasPreprepared .= False
  hasCommitted .= False
  hasPrepared .= False
  vmAccepted .= False
  pendingRound .= Nothing
  sentRoundChange .= Nothing

  when (isJust self) $ isValidator .= (Validator (fromJust self) `elem` vals)

applyValidatorChanges :: MonadState BlockstanbulContext m =>
                         BlockHeader -> m ()
applyValidatorChanges BlockHeader{} = pure ()
applyValidatorChanges hdr = do
  let removed = getBlockRemovedValidators hdr
  validators %= (S.union . S.fromList $ getBlockNewValidators hdr)
  validators %= (flip S.difference $ S.fromList removed)
  stakes %= applyStakeDelta removed (M.fromList $ getBlockStakeUpdates hdr)

-- | A round ahead of this node's, but near enough to move it. Rounds grow by one
-- per round change, so no honest validator is ever remotely this far ahead. A
-- round further out can only be a bid to wrap the round counter, a Word256, back
-- to zero, after which round changes would no longer advance it.
aheadWithinReach :: View -> RoundNumber -> Bool
aheadWithinReach v rn = _round v < rn && rn - _round v <= 2 ^ (32 :: Int)

-- | A PREPARE or COMMIT for a higher round of the current sequence is a round-change
-- certificate: evidence the network moved on. Buffer the sender, keep the message
-- moving through the mesh, and once more than a third of the weight has shown at that
-- round, catch up to it (see '_catchUpVotes'). A node only prepares or commits at the
-- round it is on, so more than a third there means at least one honest validator
-- reached it; catching up only lets this node take part, since a commit still needs a
-- supermajority. This is what unsticks a node whose round fell behind the live one (a
-- restart or replay lands it at the committed header's round) without waiting for its
-- own view timer.
noteCatchUp :: StateMachineM m => MsgAuth -> View -> TrustedMessage -> ConduitM InEvent EOutEvent m ()
noteCatchUp auth v' msg = do
  let rn = _round v'
  -- Every such message is passed on, a validator's COMMIT after its PREPARE
  -- included: peers may need it for their quorum, and p2p never resends a
  -- message it has seen. The sender set only counts weight toward catching up.
  yieldL $ OMsg auth msg
  votes <- catchUpVotes <%= M.alter (Just . S.insert (Validator $ sender auth) . fromMaybe S.empty) rn
  weights <- gets currentVoteWeights
  let voters = fromMaybe S.empty $ M.lookup rn votes
  chainId' <- use chainId
  when (toInteger (_sequence v') + 1 >= wholeMessageSigningBlock chainId' && hasMinority weights voters) $ do
    $logInfoS "blockstanbul/roundchange" . T.pack $ printf "Catching up to round %s on a certificate" (show rn)
    nextRound (Round rn)

commitBlock :: StateMachineM m =>
               Block -> ConduitM InEvent EOutEvent m ()
commitBlock blk = do
  lift . applyValidatorChanges $ blockBlockData blk
  yieldR $ ToCommit blk
  let hsh = blockHash blk
      blockNo = blockHeaderBlockNumber $ blockHeader blk
  $logInfoS "blockstanbul" . T.pack $
    printf "Committed block #%d (%s)" blockNo (shortDescription hsh)
  lastParent .= Just hsh
  let blockRound = getBlockRound (blockBlockData blk)
  lastRound .= blockRound
  -- Catch the view round up to the committed block's round. Rounds persist across
  -- heights, and the others committed this block at its header round or a later one.
  -- A block that reaches this node by replay or sync advances its height only, so
  -- without this the node sits on its old round: it rejects every proposal of the
  -- next height as a view mismatch, misses its own slot, and the round change that
  -- costs is what finally moves it. One validator a block behind during a round
  -- change was enough to start that. A block committed here by its own quorum has a
  -- header round at or below the view round, so this changes nothing for it.
  view . round %= max (fromIntegral blockRound)
  clearLock
  myBlock .= Nothing
  whenM (use hasPreprepared) $
    recordProposal
  s <- use $ view . sequence
  nextRound . Sequence $ s + 1

handleUnannouncedBlock :: StateMachineM m => Block -> ConduitM InEvent EOutEvent m ()
handleUnannouncedBlock blk' = do
  when flags_test_mode_bypass_blockstanbul $
    lift (stampAndSeal blk') >>= commitBlock
  ppl <- use proposal
  leader <- use proposer
  self <- use selfAddr
  sealedBlk <- lift $ stampAndSeal blk'
  myBlock ?= sealedBlk
  when (isNothing ppl && Just leader == fmap Validator self) $ do
    v <- use view
    mLocked <- use blockLock
    let realSealed = fromMaybe sealedBlk mLocked
    wantParent <- use lastParent
    seqNo <- use (view . sequence)
    case assertChainConsistency seqNo wantParent realSealed of
      Left err -> do
        $logWarnS "blockstanbul" $ "Retrying to build block: " <> err
        when (isJust mLocked) $ do
          -- TODO(tim): It may make sense to crash here, but it's also possible that
          -- peers will be able to commit the lock and historic replay of it
          -- could absolve us.
          $logErrorS "blockstanbul" "Lock has wrong block number; cannot commit"
      Right () -> do
        hasPreprepared .= True
        proposal .= Just realSealed
        whenM mayVote $ do
          msg <- signMessage (Preprepare v realSealed)
          yieldR msg
          yieldR $ RunPreprepare realSealed

eventLoop ::
  ( MonadIO m,
    MonadLogger m,
    HasVault m
  ) =>
  BlockstanbulContext ->
  ConduitM InEvent EOutEvent m BlockstanbulContext
eventLoop ctx = execStateC ctx $
  awaitForever $ \ev -> do
    lift debugShowCtx
    authz <- lift $ isAuthorized ev
    recordAuthResult authz
    v <- use view
    case authz of
      AuthFailure _ -> return ()
      AuthSuccess -> case ev of
        ValidatorBehaviorChange vc -> do
          case vc of
            ForcedValidator fv -> modify' $ validatorBehavior .~ fv
          valB <- use validatorBehavior
          $logInfoLS "blockstanbul/ValidatorBehaviorChange" valB
        ValidatorChange val dir -> do
          modify' $
            validators
              %~ (if dir then S.insert else S.delete) val
          vals' <- use validators
          $logInfoLS "blockstanbul/ValidatorChange" . T.pack $
            concat
              [ "Validator ",
                format val,
                " was ",
                if dir then "added" else "removed",
                ". New validator set: ",
                show . map format . S.toList $ vals'
              ]
        ForcedConfigChange cc -> do
          $logWarnLS "blockstanbul/config_change" cc
          case cc of
            ForcedRound rn ->
              if rn >= _round v
                then nextRound (Round rn)
                else
                  $logErrorS "blockstanbul/config_change" . T.pack $
                    printf "Refusing to move round backwards in time %d to %d" (_round v) rn
            ForcedSequence s ->
              if s >= _sequence v
                then nextRound (Sequence s)
                else
                  $logErrorS "blockstanbul/config_change" . T.pack $
                    printf "Refusing to move sequence backwards in time %d to %d" (_sequence v) s
        PreviousBlock blk -> do
           -- nodes here will be syncing and looking to verify each block in the chain
          realValidators <- use validators
          realStakes <- use stakes
          activation <- use stakingActivation
          chainId' <- use chainId
          lastRound' <- use lastRound
          seqNo <- use $ view . sequence
          doAuthn <- use productionAuth
          eNextSeqNo <- lift $ lift $ runExceptT $ do
            -- The seals cover the header alone. A copy with another body must fail
            -- here, where the real block can still follow, not in the VM after this
            -- height has been committed with the wrong transactions.
            when (doAuthn && not (bodyMatchesHeader blk)) $
              throwE "transactions or uncles do not match the block header"
            replayHistoricBlock realValidators realStakes activation chainId' lastRound' seqNo blk
          let blockNo = number . blockBlockData $ blk
          recordMaxBlockNumber "pbft_previousblock" blockNo
          case eNextSeqNo of
            Left err -> do
              rejectHistoric
              $logErrorS "blockstanbul" . T.pack
                . printf "Rejecting historical block #%d: %s" blockNo
                $ err
              yieldR $ FailedHistoric blk
            Right _ -> do
              acceptHistoric
              $logDebugS "blockstanbul" . T.pack . printf "Accepting historical block #%d" $ blockNo
              commitBlock blk
        UnannouncedBlock blk' -> do
          -- this is for sending out a new block,
          -- may be a good candidtate for sending newCerts
          active <- gets stakingActiveNow
          let hdrVersion = blockHeaderVersion (blockBlockData blk')
          if active && hdrVersion /= 3
            then $logErrorS "blockstanbul" . T.pack $
              "Ignoring unannounced block with header version " ++ show hdrVersion
                ++ "; staking is active but the block was not built as version 3 (check stakingActivationBlock)"
            else handleUnannouncedBlock blk'
        PreprepareResponse decision -> case decision of
            -- The VM answers some time after the proposal reached it, and a
            -- round change in between clears the proposal. Only the proposal
            -- still on the table is prepared, so a late answer is never
            -- signed into another view.
            AcceptPreprepare bh -> whenM (hasSameHash bh) $ do
              vmAccepted .= True
              whenM mayVote $ do
                msg <- signMessage (Prepare v bh)
                yieldR msg
              -- The PREPARE quorum may have arrived before the VM's answer.
              commitIfPrepared v bh
            RejectPreprepare -> roundChange
        IMsg auth ppp@(Preprepare v' pp) -> do
          pr <- use proposer
          mBlockLock <- use blockLock
          case () of
            ()
              | Validator (sender auth) /= pr ->
                $logWarnS "blockstanbul/ppl" . T.pack $
                  "Rejecting proposal: proposer " ++ format (Validator $ sender auth) ++ " is not " ++ format pr
              | v /= v' -> do
                $logInfoS "blockstanbul/roundchange" . T.pack $
                  "view mismatch (us, sender): " ++ format (v, v')
                $logWarnS "blockstanbul/ppl" . T.pack $
                  printf "Rejecting proposal: " ++ format v' ++ " is not " ++ format v
                let intSeq = fromIntegral . _sequence
                when (_sequence v < _sequence v') $
                  yieldR $ GapFound (intSeq v) (intSeq v') (sender auth)
                when (_sequence v > _sequence v') $
                  yieldR $ LeadFound (intSeq v) (intSeq v') (sender auth)
                -- An older view means a late or re-sent copy of a proposal
                -- this proposer made before, which says nothing about the
                -- current view. Voting to change round on it would let anyone
                -- holding an old proposal skip the proposer, so ignore it and
                -- wait for the real proposal or the view timer.
                when (v < v') roundChange
              -- Compared by hash: the proposer signs the hash, which leaves
              -- out the commitment seals, so anyone relaying the proposal can
              -- change them, and a copy that differs only there is the same
              -- proposal. Compared whole, such a copy broke the lock and forced
              -- a round change.
              | isJust mBlockLock && (blockHash <$> mBlockLock) /= Just (blockHash pp) -> do
                $logWarnS "blockstanbul/ppl" "Rejecting proposal: block does not match lock"
                $logInfoS "blockstanbul/roundchange" "lock mismatch"
                roundChange
              | otherwise -> do
                wantParent <- use lastParent
                curCtx <- get
                now <- liftIO getCurrentTime
                case assertChainConsistency (_sequence v) wantParent pp
                       >> checkProposalTimestamp (_maxTimestampDrift curCtx) now pp
                       >> checkProposalHeader curCtx v' pp of
                  Left err -> do
                    $logWarnS "blockstanbul/ppl" $ "Rejecting proposal: " <> err
                    $logInfoS "blockstanbul/roundchange" "chain inconsistency"
                    roundChange
                  Right () -> do
                    wasProposed <- isJust <$> use proposal
                    unless wasProposed $ do
                      yieldL $ OMsg auth ppp
                      proposal .= Just pp
                      -- run in vm before sending prepare
                      whenM mayVote . yieldR $ RunPreprepare pp
        IMsg auth ppp@(Prepare v' di) -> do
         when (_sequence v == _sequence v' && aheadWithinReach v (_round v')) $ noteCatchUp auth v' ppp
         when (v == v') $ do
          preparers <- use prepared
          unless (M.member (Validator $ sender auth) preparers) . yieldL $ OMsg auth ppp
          prepared %= M.insert (Validator $ sender auth) di
          commitIfPrepared v di
        IMsg auth ccc@(Commit v' di seal) -> do
         when (_sequence v == _sequence v' && aheadWithinReach v (_round v')) $ noteCatchUp auth v' ccc
         when (v == v') $ do
          committors <- use committed
          unless (M.member (Validator $ sender auth) committors) . yieldL $ OMsg auth ccc
          -- A validator's later COMMIT for the same digest keeps the seal it
          -- sent first; one for another digest replaces it.
          cs <- committed <%= M.insertWith (\new old -> if fst new == fst old then old else new) (Validator $ sender auth) (di, seal)
          weights <- gets currentVoteWeights
          let votes = M.filter ((== di) . fst) cs
              quorum = hasSupermajority weights $ M.keysSet votes
          sameHash <- hasSameHash di
          -- TODO(tim): Is it necessary to check that we have prepared?
          hasSent <- use hasCommitted
          when (quorum && sameHash && not hasSent) $ do
            hasCommitted .= True
            ppl <- use proposal
            case ppl of
              Nothing -> error "TODO(tim): Decide how to handle this"
              Just blk -> do
                let seals = map snd $ M.elems votes
                let blockNo = number . blockBlockData $ blk
                recordMaxBlockNumber "pbft_commit" blockNo
                commitBlock $ addCommitmentSeals seals blk
        IMsg auth rc@(RoundChange vn _) -> do
          let intSeq = fromIntegral . _sequence
          when (_sequence v < _sequence vn) $
            yieldR $ GapFound (intSeq v) (intSeq vn) (sender auth)
          when (_sequence v == _sequence vn && aheadWithinReach v (_round vn)) $ do
            let rn = _round vn
            mSigners <- use $ roundChanged . at rn
            case S.member (Validator $ sender auth) <$> mSigners of
              Just True -> return ()
              _ -> do
                rs <- roundChanged <%= M.alter (Just . S.insert (Validator $ sender auth) . fromMaybe S.empty) rn
                weights <- gets currentVoteWeights
                sentRN <- use pendingRound
                let voters = fromMaybe S.empty $ M.lookup rn rs
                when (hasMinority weights voters && Just rn > sentRN) $ do
                  pendingRound .= Just rn
                  $logInfoS "blockstanbul/roundchange" "agreed change"
                  whenM mayVote $ do
                    rawMsg <- createRoundChangeMessage vn
                    msg <- signMessage rawMsg
                    sentRoundChange ?= msg
                    yieldR msg
                when (hasSupermajority weights voters) $ do
                  next <- use pendingRound
                  case next of
                    Nothing -> error "TODO(tim): a round was voted on without existing"
                    Just r -> nextRound (Round r)
                -- Gossip the inbound message unchanged. A new nonce would
                -- defeat P2P rlpHash dedup and amplify every vote.
                yieldL $ OMsg auth rc
                return ()
        Timeout tv -> case _sequence tv `compare` _sequence v of
          LT -> $logInfoS "blockstanbul" . T.pack $
            printf "Ignoring stale timeout for %s (now %s)" (format tv) (format v)
          GT -> $logWarnS "blockstanbul" . T.pack $
            printf "Ignoring timeout for a future sequence %s (now %s)" (format tv) (format v)
          EQ -> case _round tv `compare` _round v of
            LT ->
              let msg = printf "Ignoring stale timeout for %v (now %v)" (_round tv) (_round v)
               in $logInfoS "blockstanbul" . T.pack $ msg
            EQ -> do
              $logWarnS "blockstanbul" . T.pack $ printf "Round %v timed out" (_round tv)
              $logInfoS "blockstanbul/roundchange" "timeout"
              roundChange
            GT -> error $ printf "We're in a time loop: %v was received at now=%v" (_round tv) (_round v)

loopback :: EOutEvent -> Maybe InEvent
loopback (Right (OMsg a m)) = Just $ IMsg a m
loopback _ = Nothing

sendMessages' ::
  ( MonadIO m,
    MonadLogger m,
    HasBlockstanbulContext m,
    HasVault m
  ) =>
  [InEvent] ->
  m [EOutEvent]
sendMessages' wms = do
  -- It may be somewhat confusing, but there are actually 2 StateTs with BlockstanbulContext
  -- Every run of the conduit has one, but the outer monad preserves the context between runs.
  ctx <- getBlockstanbulContext
  let base =
        yieldMany wms
          .| iterMC recordInEvent
          .| iterMC (inShortLog "blockstanbul/InShortLog")
          .| iterMC ($logDebugS "blockstanbul/InEvent" . T.pack . format)
          .| eventLoop ctx
          `fuseUpstream` ( iterMC recordOutEvent
                             .| iterMC (outShortLog "blockstanbul/OutShortLog")
                             .| iterMC ($logDebugS "blockstanbul/OutEvent" . T.pack . format . fromE)
                         )
  (ctx', evs) <- runConduit $ fuseBoth base sinkList
  putBlockstanbulContext ctx'

  recordValidator (_isValidator ctx') (_validatorBehavior ctx')
  forM_ (_selfAddr ctx') $ recordNodeIdentity . T.pack . formatAddressWithoutColor

  return evs

sendMessages :: (MonadIO m, MonadLogger m, HasBlockstanbulContext m, HasVault m) => [InEvent] -> m [OutEvent]
sendMessages = fmap (map fromE) . sendMessages'

sendAllMessages :: (MonadIO m, MonadLogger m, HasBlockstanbulContext m, HasVault m) => [InEvent] -> m [OutEvent]
sendAllMessages wms = do
  eout <- sendMessages' wms
  let out = fromE <$> eout
  $logDebugS "sendAllMessages" . T.pack $ format out
  case mapMaybe loopback eout of
    [] -> return out
    wms' -> (out ++) <$> sendAllMessages wms'

currentView :: (HasBlockstanbulContext m) => m View
currentView = _view <$> getBlockstanbulContext

recordInEvent :: (MonadIO m) => InEvent -> m ()
recordInEvent ev =
  let inc txt = liftIO $ withLabel inEventMetric txt incCounter
   in case ev of
        IMsg _ Preprepare {} -> inc "preprepare_message"
        IMsg _ Prepare {} -> inc "prepare_message"
        IMsg _ Commit {} -> inc "commit_message"
        IMsg _ RoundChange {} -> inc "roundchange_message"
        Timeout {} -> inc "timeout"
        UnannouncedBlock {} -> inc "unannounced_block"
        PreviousBlock {} -> inc "previous_block"
        PreprepareResponse {} -> inc "preprepare_response"
        ForcedConfigChange {} -> inc "forced_config_change"
        ValidatorBehaviorChange {} -> inc "validator_behavior_change"
        ValidatorChange {} -> inc "validator_change"

recordOutEvent :: (MonadIO m) => EOutEvent -> m ()
recordOutEvent eev =
  let inc txt = liftIO $ withLabel outEventMetric txt incCounter
   in case fromE eev of
        OMsg _ Preprepare {} -> inc "preprepare_message"
        OMsg _ Prepare {} -> inc "prepare_message"
        OMsg _ Commit {} -> inc "commit_message"
        OMsg _ RoundChange {} -> inc "roundchange_message"
        ToCommit {} -> inc "to_commit_block"
        FailedHistoric {} -> inc "failed_historic"
        ResetTimer {} -> inc "reset_timer"
        GapFound {} -> inc "gap_found"
        LeadFound {} -> inc "lead_found"
        RunPreprepare {} -> inc "run_preprepare"
        ProposerStatus {} -> inc "proposer_status"
