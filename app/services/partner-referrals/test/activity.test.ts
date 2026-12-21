// Checks that need no database: which events count, for whom, and at what
// USD value. Run with `npm test`.
process.env.METAL_FORGE = "f0".repeat(20);
process.env.STRATO_STAKING = "f1".repeat(20);
import assert from "assert";
import axios from "axios";
import { activityOf, ChainEvent, learn, State } from "../src/indexer/activity";
import { fromCirrusRow, learnDecimals } from "../src/indexer/cirrus";
import { parseJsonPreservingBigInts } from "../src/utils/num";

const oracle = "0000000000000000000000000000000000001002";
const factory = "000000000000000000000000000000000000100a";
const lendingPool = "0000000000000000000000000000000000001005";
const bridge = "0000000000000000000000000000000000001008";
const cdpEngine = "0000000000000000000000000000000000001011";
const metalForge = "f0".repeat(20);
const staking = "f1".repeat(20);
const usdst = "aa".repeat(20);
const eth = "bb".repeat(20);
const unpriced = "cc".repeat(20);
const sixDecimals = "c6".repeat(20);
const notAToken = "c0".repeat(20);
const pool = "d1".repeat(20);
const poolV3 = "d3".repeat(20);
const alice = "11".repeat(20);
const router = "22".repeat(20);

let id = 0;
const ev = (name: string, address: string, args: Record<string, unknown>, txSender = alice): ChainEvent => ({
  blockHash: "b1", eventIndex: ++id, address, name, blockTs: new Date("2026-11-11T12:00:00Z"), txSender, args,
});
const state: State = { prices: new Map(), decimals: new Map([[usdst, 18], [eth, 18], [sixDecimals, 6], [notAToken, null]]), pools: new Map(), dirtyPrices: new Set(), dirtyPools: new Set() };
const usd = (e: ChainEvent) => activityOf(e, state)?.usdWad.toString() ?? null;

// A Cirrus row as served: uint256 as bare numbers, arrays as JSON text.
const raw = `[{"id":7,"address":"${oracle}","block_hash":"b7","block_number":"7","event_index":1,"block_timestamp":"2026-11-11 12:00:00 UTC","transaction_sender":"${alice}","event_name":"BatchPricesUpdated","attributes":{"assets":"[\\"${usdst}\\", \\"${eth}\\"]","priceValues":"[1000000000000000000, 2000000000000000000000]"}}]`;
const batch = fromCirrusRow((parseJsonPreservingBigInts(raw) as any[])[0])!;
assert.strictEqual(batch.blockTs.toISOString(), "2026-11-11T12:00:00.000Z");

// Prices and pools are only learned from the trusted oracle and factory
learn({ ...batch, address: "ee".repeat(20) }, state);
learn(ev("NewPool", "ee".repeat(20), { pool, tokenA: usdst, tokenB: eth }), state);
assert.strictEqual(state.prices.size + state.pools.size, 0, "untrusted emitters teach nothing");
learn(batch, state);
learn(ev("NewPool", factory, { pool, tokenA: usdst, tokenB: eth }), state);
learn(ev("NewPoolV3", factory, { pool: poolV3, tokenA: eth, tokenB: unpriced, fee: "3000" }), state);
assert.strictEqual(state.prices.get(eth), 2000n * 10n ** 18n);
assert.deepStrictEqual([...state.dirtyPools], [pool, poolV3]);

// Swaps: valued by the input, credited to the transaction's sender
const swap = { sender: router, tokenIn: eth, tokenOut: usdst, amountIn: "500000000000000000", amountOut: "1" };
assert.deepStrictEqual(activityOf(ev("Swap", pool, swap), state), {
  blockHash: "b1", eventIndex: id, account: alice, blockTs: new Date("2026-11-11T12:00:00Z"), usdWad: 1000n * 10n ** 18n,
});
assert.strictEqual(usd(ev("Swap", "ee".repeat(20), swap)), null, "a Swap from an unknown contract is not counted");
assert.strictEqual(usd(ev("Swap", pool, { ...swap, tokenIn: unpriced })), "1", "falls back to the output leg");
// PoolV3: signed amounts, tokens from the factory's NewPoolV3; the positive amount is the input
assert.strictEqual(usd(ev("Swap", poolV3, { amount0: "-1000000000000000000", amount1: "5" })), (2000n * 10n ** 18n).toString(), "unpriced input: output leg");
learn(ev("NewPoolV3", factory, { pool: "d4".repeat(20), tokenA: eth, tokenB: usdst, fee: "500" }), state);
assert.strictEqual(usd(ev("Swap", "d4".repeat(20), { amount0: "-1000000000000000000", amount1: "1900000000000000000000" })), (1900n * 10n ** 18n).toString(), "token1 in");
assert.strictEqual(usd(ev("Swap", "d4".repeat(20), { amount0: "1000000000000000000", amount1: "-1900000000000000000000" })), (2000n * 10n ** 18n).toString(), "token0 in");

// The other counted events, each from its trusted contract only
const deposit = { asset: usdst, amount: "250000000000000000000" };
const expected = (250n * 10n ** 18n).toString();
assert.strictEqual(usd(ev("MetalMinted", metalForge, { buyer: alice, payToken: usdst, payAmount: deposit.amount })), expected);
assert.strictEqual(usd(ev("DepositCompleted", bridge, { stratoRecipient: alice, stratoToken: usdst, stratoTokenAmount: deposit.amount }, router)), expected);
assert.strictEqual(usd(ev("Deposited", lendingPool, { user: alice, ...deposit })), expected);
assert.strictEqual(usd(ev("SuppliedCollateral", lendingPool, { user: alice, ...deposit })), expected);
assert.strictEqual(usd(ev("Deposited", cdpEngine, { owner: alice, ...deposit })), expected);
assert.strictEqual(usd(ev("Deposited", "ee".repeat(20), { user: alice, ...deposit })), null);
assert.strictEqual(usd(ev("Deposited", lendingPool, { user: alice, asset: unpriced, amount: "1" })), null, "unpriced asset");

// Staking: the STRATO amount, signed, and no USD; an unstake is the start of its unbonding
const stakeOf = (e: ChainEvent) => { const s = activityOf(e, state); return s && [s.account, s.usdWad, s.stakeWad]; };
assert.deepStrictEqual(stakeOf(ev("Staked", staking, { user: alice, validator: router, amount: "80490344883145873703" }, router)), [alice, 0n, 80490344883145873703n]);
assert.deepStrictEqual(stakeOf(ev("UnbondingStarted", staking, { user: alice, validator: router, requestId: "1", amount: "5", releaseTime: "9" })), [alice, 0n, -5n]);
assert.strictEqual(stakeOf(ev("Staked", "ee".repeat(20), { user: alice, validator: router, amount: "5" })), null, "a Staked from another contract is not counted");
assert.strictEqual(stakeOf(ev("SelfBonded", staking, { operator: alice, validator: router, amount: "5" })), null, "an operator's self-bond is not a stake");

// An amount is in its token's own decimals: 1,000 of a six-decimal token at $5 is $5,000
learn(ev("PriceUpdated", oracle, { asset: sixDecimals, price: "5000000000000000000" }), state);
assert.strictEqual(usd(ev("Deposited", cdpEngine, { owner: alice, asset: sixDecimals, amount: "1000000000" })), (5000n * 10n ** 18n).toString());
// A priced asset without a token record values nothing
learn(ev("PriceUpdated", oracle, { asset: notAToken, price: "5000000000000000000" }), state);
assert.strictEqual(usd(ev("Deposited", cdpEngine, { owner: alice, asset: notAToken, amount: "1000000000" })), null);

// Decimals as Cirrus serves them: a record with none on it is not a zero-decimal token, and stays uncounted
(axios as any).get = async () => ({ data: [{ address: usdst, customDecimals: 18 }, { address: eth, customDecimals: 0 }, { address: unpriced, customDecimals: null }] });
const served: State = { ...state, decimals: new Map() };
learnDecimals(served, [usdst, eth, unpriced, notAToken]).then(() => {
  assert.deepStrictEqual([...served.decimals], [[usdst, 18], [eth, 0], [unpriced, null], [notAToken, null]]);
  console.log("activity.test: OK");
});
