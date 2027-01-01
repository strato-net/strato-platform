# The two helium block-cost steps (250k→300k, 900k→950k)

A replay of helium on develop, timed in 1,500-block windows, shows block
processing cost roughly doubling between heights 250,000 and 300,000 and
roughly tripling between 900,000 and 950,000. This note records what the code
says about each step, separates that from what only a measurement can settle,
and lists the node work removed on the way.

Nothing in this note was re-measured. The replay dataset is restricted
(`strato-platform-private`: `strato/core/vm-runner/replay/README.md`), so every
number below is either kjameslubin's benchmark or is marked as unmeasured.

## The benchmark

Develop, ms per block (1,500-block windows), as reported:

| Height | Fees+rew | Other tx | Storage | Rest | Total | Blocks/s |
|---:|---:|---:|---:|---:|---:|---:|
| 250,000 | 0.21 | 0.64 | 1.08 | 0.47 | 2.39 | 419 |
| 300,000 | 0.31 | 1.83 | 2.23 | 0.70 | 5.07 | 197 |
| 600,000 | 0.30 | 2.01 | 1.80 | 0.79 | 4.90 | 204 |
| 850,000 | 0.32 | 2.34 | 1.70 | 0.67 | 5.04 | 199 |
| 900,000 | 0.34 | 3.04 | 1.97 | 0.83 | 6.18 | 162 |
| 950,000 | 4.08 | 9.35 | 2.26 | 1.50 | 17.19 | 58 |
| 1,050,000 | 7.18 | 2.45 | 1.26 | 1.42 | 12.31 | 81 |
| 1,150,000 | 6.09 | 3.03 | 1.91 | 2.10 | 13.13 | 76 |

Not known from the report: whether a window starts or ends at the height in
its row, and exactly which work each column times. The step-2 reading below
depends on the first (see "Step 2").

The replay runs the same code over the same blocks, so a step in ms/block has
one of two causes: a fork-gated code path that turns on at that height, or
blocks that get heavier (more or larger transactions, more storage written, or
different contract code on chain).

## Heights that change behaviour on helium

Helium is network ID 114784819836269.

| Height | What turns on | Where |
|---:|---|---|
| 76,752 | constructor publication | `strato/core/vm-tools/src/Blockchain/Forks.hs:466` |
| **250,000** | receipts root in the header (`heliumReceiptsRootForkBlock`) | `Forks.hs:86` |
| **250,000** | stake-weighted proposer selection, v3 headers (`defaultStakingActivationBlock`) | `strato/core/strato-conf/src/Blockchain/EthConf/Model.hs:354` |
| **300,000** | block-reward receipt (`heliumStakingForkBlock`) | `Forks.hs:108` |
| **300,000** | stake events read from governance (`defaultStakingEventsFromGovernanceBlock`) | `Model.hs:378` |
| 750,000 | fully evaluated emit args | `Forks.hs:208` |
| 860,000 | argument types | `Forks.hs:336` |
| **900,000** | STRATO is the native currency (`stratoGasForkBlock`) | `Model.hs:412` |
| **900,000** | FeeRouter activation (`fork: 900000`, becomes `_activationBlock`) | `app/contracts/deploy/networks.js:9` |
| 1,200,000 | consensus changes read from state; RLP encode | `Forks.hs:185`, `Forks.hs:267` |
| 1,217,000 | replay protection, caught failure, arg reference, codeless import | `Forks.hs:282`, `:299`, `:352`, `:388` |
| 1,300,000 | SolidVM flag day | `Forks.hs:228` |

## Step 1: 250,000 → 300,000 (Total 2.39 → 5.07)

### Proven by code

Two pieces of per-block node work start at 250,000.

- **Receipts were built twice per block.** From the receipts-root fork the
  verifier builds one `Receipt` per transaction to check the header's root, and
  `addBlock` built the same list again for the indexer's `RanBlock` event.
  Building a receipt (`txRunResultToReceipt`,
  `strato/core/vm-tools/src/Blockchain/Bagger/Transactions.hs:589`) walks every
  event arg through `valueToTypedArg`, reading the IORefs of aggregate args, so
  the second walk was pure waste. **Removed here**: see "Changes made".
- **A shadow derivation of the consensus changes ran every block.** While
  staking is active and the consensus-from-state fork is not, i.e. helium
  blocks 250,000 to 1,199,999 and forktest blocks below 10,000,
  `blockConsensusDeltas` read governance's validators and weights
  (`governanceValidatorsAndStakes`, `Transactions.hs:400`), compared them with
  the events-derived changes (`shadowMismatch`), logged any disagreement and
  returned the events-derived changes. That is 1 + 2n storage reads of 0x100
  per block for n validators (`validators.length`, then `validators[i]` and
  `validatorStake[addr]` for each), plus a warning on every disagreeing block.
  It decided nothing, and on helium it re-reports history the fork settled
  long ago. Upquark never ran it (its staking activation and its fork are the
  same height), and neither did networks without staking. **Now off by
  default**: see "Changes made".

Both are per-block constants. Neither scales with the number of transactions,
so neither can account for a ×2.9 rise in Other tx or ×2.0 in Storage.

Nothing else fork-gated at 250,000 or 300,000 runs per transaction. The
300,000 changes select whose events carry stake weights and fold the
block-reward call's events into the first receipt, both per block.

### Not provable without data

The columns that moved most, Other tx (0.64 → 1.83) and Storage (1.08 → 2.23),
are transaction execution and storage-trie writes, and no fork-gated code runs
there. An earlier profile of helium around block 105k
(`strato-platform-private`: `strato/VM/SolidVM/solid-vm-native/notes/VM_SPEEDUP_NOTES.md`)
found per-transaction cost uniform (0.538 ms/tx, with only 32 of 182k
transactions above 50 ms) and `flushMemStorageDB` at 0.738 ms/block, growing
with the chain. If that still holds, a ×2–3 rise in those two columns means
more or heavier transactions per block, or more storage slots written per
block, between 250k and 300k. DeFi contracts going live in that range would
explain it; that is a guess.

**Unmeasured**: the benchmark has no transactions/block or storage-writes/block
column, so how much of the step is workload cannot be stated. The two
per-block items above are expected to be a small part of it; their size is
also unmeasured.

## Step 2: 900,000 → 950,000 (Total 6.18 → 17.19)

### Proven by code: Fees+rew is the fee contract

Every transaction's fee is a DELEGATECALL of `decide` at 0xDEC1DE
(`payFees`, `strato/core/vm-runner/src/Blockchain/BlockChain.hs:648`), which
runs whatever fee contract DeciderState (0xDEC1DE02) names. Once per block,
`payBlockRewards` (`BlockChain.hs:697`) calls `getImplContract` on DeciderState
and then `payBlockRewards` on the contract it names. The node code of both
calls is the same before and after 900,000; what they execute is on-chain
contract code.

On helium that contract is a FeeRouter. Its activation is 900,000
(`networks.js:9`). Reading the source on develop
(`app/contracts/concrete/Staking/FeeRouter.sol`):

Before activation `payFees` (`FeeRouter.sol:305`) charges what
`DeciderState.payFees` charges
(`strato/core/strato-genesis/resources/strato/DeciderState.sol:38-47`), one
voucher `burn` attempt and otherwise one USDST `transfer`, plus the
`_staking()` lookup, the two events and `staking.processBlock()` listed below.

From activation, per transaction, for a payer without a voucher:

- a voucher `burn` try (`:319`) that reverts for most payers;
- `_staking()` (`:121-129`): governance `stakingContract()` inside a try;
- `getImplContract()` on DeciderState, twice (`:333` and `:356`);
- `stratoFeeQuote()` on the router and STRATO `balanceOf`;
- if the payer holds enough STRATO: `approve`, then `sinkFee` (a call into the
  router, which does `transferFrom`);
- otherwise `_buyStratoShortfall` (`:384-390`): USDST `allowance`, `approve`
  (whose cap `_maxShortfallInput` calls `token0()` and `quoteGasExactOutput`),
  `buyAndSinkFee` (`:395-418`: `getImplContract`, `_maxShortfallInput` again,
  `balanceOf`, `transferFrom`, `approve`, `token0()`, a full
  concentrated-liquidity `pool.swap`, `approve(0)`, a refund `transfer`), and
  an `approve` back to the old allowance;
- two events, `FeePaid` and `GasFeeReceipt` (`:355-356`);
- `staking.processBlock()` (`:358-362`) on every transaction. In
  `StratoStaking.sol` it runs `_syncFees` (`:1646`, a USDST `balanceOf`) each
  time, and `_processPrevBlock` and `_payProduction` (`:1675`, `:1698`) once
  per block.

From activation, per block, `FeeRouter.payBlockRewards` (`:193-200`):

- `_quoteStratoFee` / `_priceStratoFee` (`:210-259`), the pool TWAP: `token0`,
  `token1`, `decimals` twice, `liquidity`, `observe`, `getSqrtRatioAtTick`;
- `_payBlockReward` (`:267-303`): the `_staking()` lookup, `stratoToken()`,
  `approve`, and `creditBlockReward`, which on develop begins
  `require(false, "SS: block reward disabled")` (`StratoStaking.sol:1497`). It
  reverts, is caught, and no reward is paid, every block. The runbook
  (`app/contracts/deploy/RUNBOOK-strato-gas-activation.md:17`, `:146`) says
  helium has paid no block reward since 858387.

The earlier profile put `payBlockRewards` at about 3% of wall time when it was
the DeciderState path (two VM calls per block); it is now a dozen or more.

Counting the calls listed: from activation a fee costs about a dozen internal
calls when the payer holds the STRATO, and twenty or more, one of them a full
pool swap, when it does not, against the one or two of the legacy path. A
fixed extra cost per transaction of that size is consistent with Fees+rew
jumping and then staying high (4.08, 7.18, 6.09). **Unmeasured**: the time per
call and the share of payers on each path.

**Which code was read.** The call inventory above is the FeeRouter source on
develop. Helium executes the bytes that were installed at each height. The
runbook names HeliumFeeRouterV6, code `b01ce4cc…6aec`, installed at block
863930 (V5 `7b9caebb…b5ca` from 858387, V4 `76a6839f…9da9d6` from 803253).
**Not checked**: that V6's deployed source matches develop's, and whether a
later version was installed between 900,000 and 1,150,000. Confirming it means
reading DeciderState's `currentFeeContract` at a block in each window and
comparing that contract's code hash and source with develop's.

**Window alignment.** The router is installed from 863930 and activates at
900,000. If the "900,000" window is blocks 900,000–901,499, activation should
already show in it, and it does not (Fees+rew 0.34). If the window ends at
900,000, it is entirely pre-activation and the step at 950,000 is activation.
The second reading fits; which one the benchmark uses is not known here.

### Fixed by chain history

Blocks 900,000 to 1,150,000 execute the contract bytes that were on chain when
they were sealed. No node change can make that contract do fewer calls; only a
faster interpreter, trie or storage layer makes those blocks cheaper to
replay. Step 2's Fees+rew is a property of the deployed contracts, not a node
regression, and this change does not fix it.

### Other per-transaction node work from 900,000

- `isStratoGasForkActive` turns on the STRATO quote precheck
  (`BlockChain.hs:457`, `quotedStratoFee` at `Transactions.hs:243`): two
  storage reads per transaction, of a quote the block's `payBlockRewards`
  already froze before any transaction ran. This is a consensus-visible check
  (it rejects transactions whose signed bound is below the quote); caching it
  per block is possible, but is not done here.
- Each fee emits two events, which widens receipts, Cirrus actions and the
  indexer stream.

### Not provable without data: the 950k Other-tx spike

Other tx is 9.35 at 950k and falls back to 2.45 and 3.03 at 1.05M and 1.15M,
while Fees+rew stays high. A fork effect would persist, and the fee
DELEGATECALL is counted in Fees+rew, so this reads as a transient workload in
a window around 950k, such as a burst of heavy calls. **Unmeasured**: which
transactions those are.

## Changes made

Both are consensus-neutral: headers, roots, returned deltas and the indexer
payload are unchanged, so there is no fork height and no upgrade order.

1. **Receipts once per block.** `addBlock` builds the block's receipts once
   (`blockReceipts`, `Transactions.hs:569`; none before the receipts-root
   fork) and passes the list both to the verification step
   (`verifyBlockWithReceipts`, `BlockChain.hs:279`) and to the `RanBlock`
   payload (RLP bytes of the same list, still only when
   `--disableSqlIndexing` is off). `verifyBlock` keeps its signature and builds
   the receipts itself, for `Executable/EthereumVM2.hs:180`. Receipt building
   only reads IORef'd values that nothing mutates after execution, so one
   evaluation gives what two did.
2. **Shadow derivation behind a flag.** The pre-fork comparison now runs only
   with `--shadowConsensusFromState` (vm-runner, default off;
   `strato/core/vm-tools/src/Blockchain/VMOptions.hs`; `strato-up` and
   `strato-setup` take it and add it to vm-runner's command line). Off, the
   pre-fork branch returns the events-derived changes with no storage read.
   On, it behaves exactly as before. The returned changes are the same either
   way, and the post-fork branch is untouched. The choice lives in
   `consensusDeltaSource` / `consensusDeltasBy` (`Transactions.hs:500`,
   `:510`).

   Effect: with the default, helium blocks 250,000 to 1,199,999 and forktest
   blocks below 10,000 no longer log `consensusFromState/shadow` "events and
   state disagree" warnings. Anyone who wants that rehearsal turns the flag on.

**Expected gain, unmeasured**: one receipt walk per block from 250,000, and
1 + 2n governance reads per block for helium 250,000–1,199,999. Neither
explains either step on its own.

## What this means

Step 1 is, as far as the code shows, workload: blocks from about 300k carry
more execution and more storage writes, plus two per-block costs that are now
gone. Step 2 is mostly the fee contract that activates at 900,000: from then
on every transaction pays through a FeeRouter that makes a dozen to twenty or
more internal calls, and that is fixed by chain history. The 950k Other-tx
spike is a separate, transient workload. All three workload claims wait on the
measurements below.

## How to confirm

Commands and timers to run against the replay dataset; no results here.

1. **Normalise the windows.** Add transactions/block, gas/block and
   storage-slot-writes/block to each 1,500-block window, so ms/tx and ms/slot
   can be compared across heights. If ms/tx and ms/slot are flat from 250k to
   300k, step 1 is workload.
2. **Name the 950k transactions.** Turn on the per-transaction timers
   (`tx:runCode`, `tx:payFees`; see VM_SPEEDUP_NOTES.md) for a few windows
   between 940k and 960k and group the slowest transactions by target
   contract and function.
3. **Check the deployed router.** Read DeciderState's `currentFeeContract` at a
   block in each window from 850k to 1.15M and compare the code hash with
   develop's FeeRouter. Note the window alignment while at it.
4. **A/B the two node changes.** Replay the 250k–300k and 900k–950k windows on
   develop before and after this change (and with `--shadowConsensusFromState`
   on), to put a number on what they saved.

## Follow-ups that need a contract upgrade

Each needs a deployment decision and is not done here.

- Read `getImplContract` once in `FeeRouter.payFees` instead of twice.
- Stop calling `creditBlockReward` while the block reward is disabled (or make
  `_blockReward()` return 0 on such networks), saving the `stratoToken`,
  `approve` and reverting call every block.
- Make `StratoStaking.processBlock`'s `_syncFees` a once-per-block read instead
  of a `balanceOf` on every transaction.

These only help blocks sealed after the upgrade; replay of 900,000–1,150,000
does not change.
