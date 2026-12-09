{-# LANGUAGE OverloadedStrings #-}

-- | Deterministic stake-weighted proposer selection.
--
-- Every node (validators, syncing nodes and the VM) must agree on the proposer
-- for a given height and round, so this module is pure and depends only on
-- data that is available in (or derivable from) the block header and that the
-- proposer cannot choose: the chain id, the block number, the PBFT round and
-- the validator set / stake weights in force for the block (the parent's).
-- The parent hash is deliberately not part of the seed: it would let the
-- previous proposer grind the next leader by varying its block body.
module Blockchain.Strato.Model.ProposerSelection
  ( StakeMap,
    selectProposer,
    selectionSeed,
    proportionalSelectionActive,
    heliumProportionalSelectionBlock,
    forktestProportionalSelectionBlock,
    weightedPoint,
  )
where

import Blockchain.Strato.Model.ExtendedWord
import Blockchain.Strato.Model.Keccak256
import Blockchain.Strato.Model.Validator
import Data.Bits (shiftR)
import qualified Data.ByteString as B
import qualified Data.Map.Strict as M
import qualified Data.Set as S

type StakeMap = M.Map Validator Integer

-- | Helium ran stake-weighted selection under the first rule (@seed `mod` total@)
-- from its staking fork, so its history only replays with that rule below this
-- height. The height is a placeholder: helium's next flag day, shared with
-- heliumRlpEncodeForkBlock and heliumConsensusFromStateForkBlock in
-- Blockchain.Forks (vm-tools), so validators upgrade once. Move them together
-- if the flag day moves. Every validator must run a build that knows the
-- height before the chain reaches it.
heliumProportionalSelectionBlock :: Integer
heliumProportionalSelectionBlock = 1200000

-- | Forktest, the rehearsal network, also has blocks sealed under the first
-- rule, so it switches at a height too: its flag day with the other forks
-- (forktestForkBlock in Blockchain.Forks), past its idle tip (block 1196 on 16
-- November 2026). The network only makes blocks when driven, so it reaches the
-- height when a rehearsal takes it there. Shared with
-- forktestConsensusFromStateForkBlock in Blockchain.Forks (vm-tools).
forktestProportionalSelectionBlock :: Integer
forktestProportionalSelectionBlock = 10000

-- | Is the proportional pick ('weightedPoint') in force for a block?
--
-- It is everywhere except on helium and forktest below their switch heights:
-- the two networks with blocks sealed under the first rule. Upquark needs no
-- height of its own: stake-weighted selection starts there with the staking
-- fork, so the first rule never produces a block on it.
proportionalSelectionActive :: Integer -> Integer -> Bool
proportionalSelectionActive chainId height =
  not $ (chainId == heliumNetworkID && height < heliumProportionalSelectionBlock)
         || (chainId == forktestNetworkID && height < forktestProportionalSelectionBlock)
  where
    heliumNetworkID = 114784819836269
    forktestNetworkID = 7381244120123405172

-- | The point on the line of cumulative stake, in @[0, total)@, that a seed
-- picks. @total@ must be positive.
--
-- The first rule took @seed `mod` total@. Its answer for one total says
-- nothing about its answer for the next, so anyone who could move the total by
-- one unit (a few wei of stake) re-drew the proposer, and could keep re-drawing
-- until the block went to a validator of their choosing.
--
-- The proportional rule reads the seed as a fraction of 2^256 and takes that
-- fraction of the total: @(seed * total) `div` 2^256@. Each validator still
-- wins in proportion to its weight, and the pick is as deterministic as
-- before. But a small change to the total now moves the point by the same
-- small fraction, so the proposer changes only when the point lay that close
-- to a boundary between two validators.
weightedPoint :: Bool -> Integer -> Integer -> Integer
weightedPoint proportional seed total
  | proportional = (seed * total) `shiftR` 256
  | otherwise = seed `mod` total

-- | keccak256(chainId ‖ height ‖ round), as an unbounded non-negative Integer.
selectionSeed :: Integer -> Integer -> Integer -> Integer
selectionSeed chainId height rnd =
  toInteger . keccak256ToWord256 . hash $ be256 chainId <> be256 height <> be256 rnd
  where
    be256 :: Integer -> B.ByteString
    be256 = word256ToBytes . fromInteger

-- | @selectProposer chainId height validators stakes startRound round@ selects
-- the proposer for @height@ at PBFT round @round@, where @startRound@ is the
-- round the height began at (the round of the parent block; rounds persist
-- across heights and only advance on timeouts).
--
-- A round picks a validator with probability proportional to its stake
-- (validators without an entry in the stake map weigh 0); if the total weight
-- of the candidates is 0 the pick is uniform over the sorted candidate list.
-- The proposers chosen for the previous rounds of this height (at most
-- @n - 1@ of them) are excluded, so a round change always moves to a different
-- validator.
--
-- The validator set must be non-empty.
selectProposer :: Integer -> Integer -> S.Set Validator -> StakeMap -> Integer -> Integer -> Validator
selectProposer chainId height validators stakes startRound rnd
  | S.null validators = error "selectProposer: empty validator set"
  | otherwise = go firstRound (S.toAscList validators)
  where
    n = toInteger (S.size validators)
    -- only the last n-1 rounds of this height can exclude anybody
    firstRound = max startRound (rnd - (n - 1))

    go r cands =
      let pick = pickWeighted (selectionSeed chainId height r) cands
       in if r >= rnd then pick else go (r + 1) (filter (/= pick) cands)

    proportional = proportionalSelectionActive chainId height

    pickWeighted seed cands =
      let weights = [(c, max 0 (M.findWithDefault 0 c stakes)) | c <- cands]
          total = sum (map snd weights)
       in if total == 0
            then cands !! fromInteger (seed `mod` toInteger (length cands))
            else walk (weightedPoint proportional seed total) weights

    walk _ [] = error "selectProposer: exhausted weights"
    walk x ((c, w) : rest)
      | x < w = c
      | otherwise = walk (x - w) rest
