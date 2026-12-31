/**
 * PoolV3 (concentrated liquidity) service — self-contained: reads PoolV3/PoolV3Factory
 * Cirrus tables, quotes swaps by simulating the contract's tick-walking loop over
 * indexed tick data, and builds/submits PoolV3 transactions. No V2 pool code paths.
 */
import { cirrus, cirrusGetAll } from "../../utils/appApiHelper";
import { isMissingTableError } from "../../utils/cirrusErrors";
import { buildFunctionTx } from "../../utils/txBuilder";
import { governedInput } from "./user.service";
import { executeTransaction } from "../../utils/txHelper";
import * as config from "../../config/config";
import {
  POOL_V3_CONTRACTS,
  POOL_V3_SELECT_FIELDS,
  POOL_V3_TICK_SELECT_FIELDS,
  POOL_V3_POSITION_SELECT_FIELDS,
  POSITION_MANAGER_POSITION_SELECT_FIELDS,
  POOL_V3_SWAP_HISTORY_SELECT_FIELDS,
  POOL_V3_SWAP_24H_SELECT_FIELDS,
  POOL_V3_TVL_HISTORY_SELECT_FIELDS,
  V3_DEADLINE_SECONDS,
  V3_POOL_APY_MIN_TVL_USD,
} from "../../config/poolV3Constants";
import * as v3 from "../helpers/poolV3Math.helper";
import { filterRegisteredPools } from "../helpers/swapping.helper";
import { toUTCTime } from "../helpers/cirrusHelpers";
import { getOraclePrices } from "./oracle.service";
import { getNFTItem } from "./nfts.service";
import {
  PoolV3,
  PoolV3Token,
  PoolV3Quote,
  PoolV3Position,
  PoolV3AmountsPreview,
  PoolV3SwapParams,
  PoolV3MintParams,
  PoolV3IncreaseParams,
  PoolV3BurnParams,
  PoolV3CollectParams,
  PoolV3CreateParams,
  PoolV3FeeTier,
  TransactionResponse,
  SwapHistoryEntry,
  PoolV3LiquidityDistribution,
} from "@strato/shared-types";

const {
  PoolV3: PoolV3Table,
  PoolV3Ticks,
  PoolV3Positions,
  PoolV3SwapEvent,
  PoolV3Factory,
  PoolV3FactoryFeeTiers,
  PositionManagerV3Positions,
  PositionManagerV3Owners,
} = POOL_V3_CONTRACTS;

const normalizeAddress = (address: string): string => address.toLowerCase().replace(/^0x/, "");

/**
 * Parse a Cirrus numeric field to a bigint, or `undefined` when the indexer mis-serialized it.
 * The storage decoder currently emits large signed-int struct fields (feeGrowthOutside*,
 * feeGrowthInside*Last) as `{"length":"…"}` objects or non-decimal strings instead of a
 * decimal. Those aren't BigInt-convertible (and would throw), so treat them as unavailable —
 * callers must skip any computation that depends on the value rather than assume 0.
 */
const toBigIntOrUndefined = (v: unknown): bigint | undefined => {
  if (typeof v === "bigint") return v;
  if (typeof v === "number" && Number.isInteger(v)) return BigInt(v);
  if (typeof v === "string" && /^-?\d+$/.test(v)) return BigInt(v);
  return undefined;
};
const deadline = (): number => Math.floor(Date.now() / 1000) + V3_DEADLINE_SECONDS;

const approvalTx = (tokenAddress: string, spender: string, amount: string) => ({
  contractName: "Token",
  contractAddress: tokenAddress,
  method: "approve",
  args: { spender, value: amount },
});

// ============================================================================
// RAW ROW SHAPES (Cirrus)
// ============================================================================

interface RawV3Token {
  address: string;
  _name: string;
  _symbol: string;
  customDecimals: number | null;
  status: string;
  images?: { value: string }[];
}

/** Exported for unit tests (buildPool input). */
export interface RawV3Pool {
  address: string;
  fee: number;
  tickSpacing: number;
  sqrtPriceX96: string;
  currentTick: number;
  liquidity: string;
  feeGrowthGlobal0X128: string;
  feeGrowthGlobal1X128: string;
  feeProtocol: number;
  protocolFees0: string;
  protocolFees1: string;
  token0Balance: string;
  token1Balance: string;
  token0: RawV3Token;
  token1: RawV3Token;
  isPaused: boolean;
  isDisabled: boolean;
}

interface RawV3Tick {
  key: string; // tick index (mapping key)
  block_number: string; // latest write — disambiguates ghost rows for the same tick
  liquidityNet: string;
  liquidityGross: string;
  initialized: string; // "true" | "false" — read from the value JSONB via ->>, so it is text
  feeGrowthOutside0X128: string | null; // signed Q128 (null until first written)
  feeGrowthOutside1X128: string | null;
}

interface RawV3Position {
  address: string; // pool address
  key: string; // owner
  key2: string; // tickLower (nested-mapping keys are key/key2/key3, no underscore)
  key3: string; // tickUpper
  liquidity: string;
  tokensOwed0: string;
  tokensOwed1: string;
  feeGrowthInside0LastX128: string | null; // signed Q128 snapshot at last touch
  feeGrowthInside1LastX128: string | null;
}

interface RawV3SwapEvent {
  address: string; // pool the swap executed in
  id: number;
  block_timestamp: string;
  sender: string;
  recipient: string;
  amount0: string; // signed delta: positive = paid to the pool (input side)
  amount1: string;
}

// ============================================================================
// BUILDERS
// ============================================================================

const buildToken = (raw: RawV3Token): PoolV3Token => ({
  address: raw.address,
  name: raw._name,
  symbol: raw._symbol,
  decimals: raw.customDecimals ?? 18,
  image: raw.images?.[0]?.value,
});

/** Trailing window behind the 24h volume and fee-APY figures */
const APY_WINDOW_MS = 24 * 60 * 60 * 1000;

/**
 * One swap from the trailing 24h window: the input-side amount (exactly one of in0/in1
 * is non-zero) and the pool's in-range liquidity when it executed, from the Swap event.
 */
export interface Swap24h {
  in0: bigint;
  in1: bigint;
  liquidity: bigint;
}

/** Swap input sums in token terms (token0-in and token1-in separately) */
interface SwapInputs {
  in0: bigint;
  in1: bigint;
}

/**
 * Swaps since `sinceMs` per pool from the Swap event table. Each event's positive signed
 * delta is the trade's input side; `liquidity` is the in-range liquidity the swap left
 * behind, which stands in for the liquidity its fee was earned over.
 */
const fetchSwaps24h = async (
  accessToken: string,
  poolAddresses: string[],
  sinceMs: number,
): Promise<Map<string, Swap24h[]>> => {
  const byPool = new Map<string, Swap24h[]>();
  if (poolAddresses.length === 0) return byPool;
  try {
    const data = await cirrusGetAll(accessToken, `/${PoolV3SwapEvent}`, {
      address: `in.(${poolAddresses.join(",")})`,
      select: POOL_V3_SWAP_24H_SELECT_FIELDS.join(","),
      block_timestamp: `gte.${toUTCTime(new Date(sinceMs))}`,
      order: "id.asc",
    });
    type Row = { address: string; amount0: string; amount1: string; liquidity: string };
    for (const ev of (data as Row[]) ?? []) {
      const amount0 = toBigIntOrUndefined(ev.amount0) ?? 0n;
      const amount1 = toBigIntOrUndefined(ev.amount1) ?? 0n;
      const in0 = amount0 > 0n ? amount0 : 0n;
      const in1 = in0 === 0n && amount1 > 0n ? amount1 : 0n;
      if (in0 === 0n && in1 === 0n) continue;
      const swaps = byPool.get(ev.address) ?? [];
      swaps.push({ in0, in1, liquidity: toBigIntOrUndefined(ev.liquidity) ?? 0n });
      byPool.set(ev.address, swaps);
    }
  } catch {
    // the event table is created lazily on the first swap — no swaps means zero volume
  }
  return byPool;
};

/** Actual 24h swap inputs — the volume figure shown to users */
const sumInputs = (swaps: Swap24h[]): SwapInputs => {
  const sums = { in0: 0n, in1: 0n };
  for (const s of swaps) {
    sums.in0 += s.in0;
    sums.in1 += s.in1;
  }
  return sums;
};

/**
 * Swap inputs attributable to `liquidity` units of in-range liquidity: each swap's input
 * scaled by liquidity / L_at_swap, capped at the whole swap.
 *
 * This is the fee base for the per-position APY estimate. A position's cut of each swap's
 * fee is its share of the in-range liquidity AT THAT SWAP; its share of today's liquidity
 * would credit it with fees it never earned once other LPs withdraw. The cap keeps a
 * position minted after the swaps from being credited with more than the pool actually
 * collected. Swaps that left zero in-range liquidity have no usable base and contribute
 * nothing.
 *
 * Exported for unit tests.
 */
export const attributableInputs = (swaps: Swap24h[], liquidity: bigint): SwapInputs => {
  const sums = { in0: 0n, in1: 0n };
  if (liquidity <= 0n) return sums;
  for (const s of swaps) {
    if (s.liquidity <= 0n) continue;
    const share = liquidity < s.liquidity ? liquidity : s.liquidity;
    sums.in0 += (s.in0 * share) / s.liquidity;
    sums.in1 += (s.in1 * share) / s.liquidity;
  }
  return sums;
};

/** wei balance valued at the oracle price (18-decimal wei), as a plain USD number */
const usdAmount = (priceMap: Map<string, string>, tokenAddress: string, balance: string): number => {
  const price = priceMap.get(tokenAddress);
  if (!price) return 0;
  return Number((BigInt(balance) * BigInt(price)) / 10n ** 18n) / 1e18;
};

/**
 * Pool-local price map for the USD display metrics (TVL, 24h volume, APY): when exactly
 * one of the pool's tokens has an oracle price, the other's is derived from the pool's
 * own spot price (derived = spot × paired oracle price), so pairs like MEME/USDT still
 * show dollar figures instead of half-counted volume and TVL. With neither token priced
 * there is no dollar anchor and the map is returned unchanged (metrics stay 0).
 *
 * Returns a copy: the derived price is only meaningful within this pool and must not
 * leak into other pools' valuations — nor into oraclePriceWad, whose purpose is to be
 * an oracle reference INDEPENDENT of the spot price (trade paths compare the two, and
 * a spot-derived entry would make that comparison vacuously agree).
 */
const withPoolDerivedPrices = (priceMap: Map<string, string>, raw: RawV3Pool): Map<string, string> => {
  const price0 = BigInt(priceMap.get(raw.token0.address) ?? "0");
  const price1 = BigInt(priceMap.get(raw.token1.address) ?? "0");
  if ((price0 > 0n) === (price1 > 0n)) return priceMap; // both priced or neither — nothing to derive
  const priceWad = v3.sqrtPriceX96ToPriceWad(BigInt(raw.sqrtPriceX96)); // token1 per token0
  if (priceWad === 0n) return priceMap;
  const derived = new Map(priceMap);
  if (price1 > 0n) derived.set(raw.token0.address, ((priceWad * price1) / 10n ** 18n).toString());
  else derived.set(raw.token1.address, ((price0 * 10n ** 18n) / priceWad).toString());
  return derived;
};

/**
 * 24h fee income kept by LPs, in USD. The fee tier is in pips (1e6 denominator);
 * the protocol cut (packed denominators d0 + (d1 << 4), 0 = off) is deducted
 * from what LPs keep.
 */
const lpFees24hUSD = (raw: RawV3Pool, volume24hUSD: number): number => {
  const d0 = Number(raw.feeProtocol) % 16;
  const d1 = Math.floor(Number(raw.feeProtocol) / 16);
  const lpFraction = 1 - ((d0 > 0 ? 1 / d0 : 0) + (d1 > 0 ? 1 / d1 : 0)) / 2;
  return volume24hUSD * (Number(raw.fee) / 1e6) * lpFraction;
};

/** Swap inputs valued at the (pool-local) display prices, in USD */
const inputsUSD = (raw: RawV3Pool, priceMap: Map<string, string>, inputs: SwapInputs): number =>
  usdAmount(priceMap, raw.token0.address, inputs.in0.toString()) +
  usdAmount(priceMap, raw.token1.address, inputs.in1.toString());

const poolTvlUSD = (raw: RawV3Pool, priceMap: Map<string, string>): number =>
  usdAmount(priceMap, raw.token0.address, raw.token0Balance) +
  usdAmount(priceMap, raw.token1.address, raw.token1Balance);

/** One storage-history interval of a pool's token balances (`toMs` is +Infinity for the live row) */
export interface TvlSample {
  fromMs: number;
  toMs: number;
  token0Balance: string;
  token1Balance: string;
}

/** history@storage timestamps are zone-less UTC ("2026-09-21T19:40:06") or the literal "infinity" */
const parseHistoryTs = (ts: string): number =>
  ts === "infinity" ? Number.POSITIVE_INFINITY : Date.parse(ts.endsWith("Z") ? ts : `${ts}Z`);

/**
 * Per-pool token-balance intervals overlapping [sinceMs, now] from the generic storage
 * history table (every state change writes a full snapshot row; the live row has
 * valid_to = infinity). Unset storage fields come back as "" and read as 0.
 */
const fetchTvlHistory = async (
  accessToken: string,
  poolAddresses: string[],
  sinceMs: number,
): Promise<Map<string, TvlSample[]>> => {
  const byPool = new Map<string, TvlSample[]>();
  if (poolAddresses.length === 0) return byPool;
  try {
    // A storage snapshot is one per contract per block.
    const data = await cirrusGetAll(accessToken, "/history@storage", {
      address: `in.(${poolAddresses.join(",")})`,
      select: POOL_V3_TVL_HISTORY_SELECT_FIELDS.join(","),
      valid_to: `gte.${new Date(sinceMs).toISOString().slice(0, 19)}`,
      order: "valid_from.asc,address.asc,block_hash.asc",
    });
    type Row = {
      address: string;
      valid_from: string;
      valid_to: string;
      token0Balance: string | null;
      token1Balance: string | null;
    };
    for (const row of (data as Row[]) ?? []) {
      const samples = byPool.get(row.address) ?? [];
      samples.push({
        fromMs: parseHistoryTs(row.valid_from),
        toMs: parseHistoryTs(row.valid_to),
        token0Balance: (toBigIntOrUndefined(row.token0Balance) ?? 0n).toString(),
        token1Balance: (toBigIntOrUndefined(row.token1Balance) ?? 0n).toString(),
      });
      byPool.set(row.address, samples);
    }
  } catch {
    // history unavailable — callers fall back to the current TVL
  }
  return byPool;
};

/**
 * Time-weighted average TVL over [windowStartMs, windowEndMs] from storage-history
 * intervals, valued at the given prices. Time no interval covers (a pool younger than
 * the window) counts as zero TVL. Undefined when there are no samples.
 *
 * Exported for unit tests.
 */
export const timeWeightedTvlUSD = (
  raw: RawV3Pool,
  priceMap: Map<string, string>,
  samples: TvlSample[],
  windowStartMs: number,
  windowEndMs: number,
): number | undefined => {
  const span = windowEndMs - windowStartMs;
  if (samples.length === 0 || !(span > 0)) return undefined;
  let weighted = 0;
  for (const s of samples) {
    const from = Math.max(s.fromMs, windowStartMs);
    const to = Math.min(s.toMs, windowEndMs);
    if (!(to > from)) continue;
    const tvl =
      usdAmount(priceMap, raw.token0.address, s.token0Balance) + usdAmount(priceMap, raw.token1.address, s.token1Balance);
    weighted += tvl * (to - from);
  }
  return weighted / span;
};

/**
 * Annualized fee yield (%) of `feesUSD` earned over one day on `baseUSD` of capital, to two
 * decimals like the V2 pool APY. Rounding here matters: wei-sized probe swaps leave a yield
 * around 1e-16 that would pass the UI's "hide when zero" guards and render as "0.00% APY".
 */
const annualizedFeeYield = (feesUSD: number, baseUSD: number): number =>
  baseUSD > 0 ? Number(Math.max(0, (feesUSD / baseUSD) * 365 * 100).toFixed(2)) : 0;

/** Trailing-window inputs behind a pool's volume and fee-APY figures */
export interface PoolWindow {
  windowStartMs: number;
  windowEndMs: number;
  swaps: Swap24h[];
  tvlHistory: TvlSample[];
}

/** Exported for unit tests; production callers go through getPools / getPoolByAddress. */
export const buildPool = (raw: RawV3Pool, priceMap: Map<string, string>, window?: PoolWindow): PoolV3 => {
  const priceWad = v3.sqrtPriceX96ToPriceWad(BigInt(raw.sqrtPriceX96));
  const displayPrices = withPoolDerivedPrices(priceMap, raw);
  // oracle spot price of the pair (token1 per token0, same orientation as priceWad);
  // real oracle prices only — never the pool-derived fallback (see withPoolDerivedPrices)
  const price0 = BigInt(priceMap.get(raw.token0.address) ?? "0");
  const price1 = BigInt(priceMap.get(raw.token1.address) ?? "0");
  const oraclePriceWad = price0 > 0n && price1 > 0n ? (price0 * 10n ** 18n) / price1 : 0n;

  const totalLiquidityUSD = poolTvlUSD(raw, displayPrices);
  const volume24hUSD = inputsUSD(raw, displayPrices, sumInputs(window?.swaps ?? []));
  // Pool-wide average: the window's actual LP fees over the capital that earned them —
  // the time-weighted TVL across the window, or today's TVL when that is larger. Today's
  // TVL alone credits what is left after a withdrawal with a day of fees earned by capital
  // that has gone (a pool drained to dust posts a six-figure APY). Taking the larger of
  // the two never spreads the fees over less than is in the pool now either: a deposit
  // dilutes, and a pool younger than the window is not extrapolated from a few hours.
  // Out-of-range capital counts — a concentrated in-range position earns more, see
  // getPositions.
  const twaTvlUSD = window
    ? timeWeightedTvlUSD(raw, displayPrices, window.tvlHistory, window.windowStartMs, window.windowEndMs)
    : undefined;
  const feeBaseUSD = Math.max(twaTvlUSD ?? 0, totalLiquidityUSD);
  const apy =
    totalLiquidityUSD >= V3_POOL_APY_MIN_TVL_USD ? annualizedFeeYield(lpFees24hUSD(raw, volume24hUSD), feeBaseUSD) : 0;

  return {
    address: raw.address,
    token0: buildToken(raw.token0),
    token1: buildToken(raw.token1),
    fee: Number(raw.fee),
    tickSpacing: Number(raw.tickSpacing),
    sqrtPriceX96: raw.sqrtPriceX96,
    currentTick: Number(raw.currentTick),
    liquidity: raw.liquidity,
    priceWad: priceWad.toString(),
    oraclePriceWad: oraclePriceWad.toString(),
    token0Balance: raw.token0Balance,
    token1Balance: raw.token1Balance,
    feeProtocol: Number(raw.feeProtocol),
    protocolFees0: raw.protocolFees0,
    protocolFees1: raw.protocolFees1,
    totalLiquidityUSD,
    volume24hUSD,
    apy,
    isPaused: raw.isPaused,
    isDisabled: raw.isDisabled,
    poolName: `${raw.token0._symbol}/${raw.token1._symbol} ${Number(raw.fee) / 10000}%`,
  };
};

// ============================================================================
// READ OPERATIONS
// ============================================================================

const REGISTRY_PAGE_SIZE = 500;

export const fetchRawPools = async (
  accessToken: string,
  filters: Record<string, string> = {},
  /** drop the current-factory scope — for EXACT-address lookups only, where historical
   *  pools (old test factories) must still resolve (e.g. the activity feed enriches
   *  past events with pool token metadata). Listings must stay factory-scoped. */
  { anyFactory = false }: { anyFactory?: boolean } = {},
): Promise<RawV3Pool[]> => {
  const { data } = await cirrus.get(accessToken, `/${PoolV3Table}`, {
    params: {
      ...(anyFactory ? {} : { poolV3Factory: `eq.${config.poolV3Factory}` }),
      select: POOL_V3_SELECT_FIELDS.join(","),
      // uninitialized proxies/implementations have price 0
      sqrtPriceX96: "neq.0",
      ...filters,
    },
  });
  const pools = data as RawV3Pool[];
  if (anyFactory || pools.length === 0) return pools;
  // A pool names its own factory, so a listing keeps only pools the factory recorded. The
  // record is read page by page so a long one is never cut short.
  const registered: { value?: string }[] = [];
  for (let offset = 0; ; offset += REGISTRY_PAGE_SIZE) {
    const { data: page } = await cirrus.get(accessToken, `/${PoolV3Factory}-allPools`, {
      params: {
        address: `eq.${config.poolV3Factory}`,
        select: "value",
        order: "key.asc",
        limit: String(REGISTRY_PAGE_SIZE),
        offset: String(offset),
      },
    });
    const rows = Array.isArray(page) ? page : [];
    registered.push(...rows);
    if (rows.length < REGISTRY_PAGE_SIZE) break;
  }
  return filterRegisteredPools(pools, registered);
};

const attachPrices = async (accessToken: string, rawPools: RawV3Pool[]): Promise<PoolV3[]> => {
  if (rawPools.length === 0) return [];
  const tokenAddresses = [
    ...new Set(rawPools.flatMap((p) => [p.token0.address, p.token1.address])),
  ];
  const windowEndMs = Date.now();
  const windowStartMs = windowEndMs - APY_WINDOW_MS;
  const [priceMap, swaps24h] = await Promise.all([
    getOraclePrices(accessToken, {
      select: "asset:key,price:value::text",
      key: `in.(${tokenAddresses.join(",")})`,
    }),
    fetchSwaps24h(accessToken, rawPools.map((p) => p.address), windowStartMs),
  ]);
  // TVL history only matters where there were fees to spread over it
  const activePools = rawPools.map((p) => p.address).filter((a) => (swaps24h.get(a)?.length ?? 0) > 0);
  const tvlHistory = await fetchTvlHistory(accessToken, activePools, windowStartMs);
  return rawPools.map((raw) =>
    buildPool(raw, priceMap, {
      windowStartMs,
      windowEndMs,
      swaps: swaps24h.get(raw.address) ?? [],
      tvlHistory: tvlHistory.get(raw.address) ?? [],
    }),
  );
};

export const getPools = async (accessToken: string): Promise<PoolV3[]> => {
  const rawPools = await fetchRawPools(accessToken);
  const pools = await attachPrices(accessToken, rawPools);
  return pools.sort((a, b) => b.totalLiquidityUSD - a.totalLiquidityUSD);
};

/** Fee tiers currently enabled on the configured factory (tickSpacing 0 = disabled tier) */
export const getFeeTiers = async (accessToken: string): Promise<PoolV3FeeTier[]> => {
  if (!config.poolV3Factory) return [];
  const { data } = await cirrus.get(accessToken, `/${PoolV3FactoryFeeTiers}`, {
    params: {
      address: `eq.${normalizeAddress(config.poolV3Factory)}`,
      select: "key,value",
      value: "gt.0",
      order: "key.asc",
    },
  });
  return ((data as { key: number; value: number }[]) ?? []).map((row) => ({
    fee: Number(row.key),
    tickSpacing: Number(row.value),
  }));
};

export const getPoolByAddress = async (accessToken: string, poolAddress: string): Promise<PoolV3 | null> => {
  // anyFactory: an exact-address lookup is already precise — it must also resolve pools
  // from superseded factories so historical references (activity feed rows) render
  // with their token metadata instead of erroring. New-liquidity/swap flows only ever
  // see pools via the factory-scoped listings.
  const rawPools = await fetchRawPools(
    accessToken,
    { address: `eq.${normalizeAddress(poolAddress)}` },
    { anyFactory: true },
  );
  const pools = await attachPrices(accessToken, rawPools);
  return pools[0] ?? null;
};

/** All V3 pools (any fee tier, either token order) for a token pair, deepest liquidity
 *  first; disabled pools and config.hiddenSwapPools are excluded */
export const getPoolsByPair = async (accessToken: string, tokenA: string, tokenB: string): Promise<PoolV3[]> => {
  const a = normalizeAddress(tokenA);
  const b = normalizeAddress(tokenB);
  const rawPools = await fetchRawPools(accessToken, {
    or: `(and(token0.eq.${a},token1.eq.${b}),and(token0.eq.${b},token1.eq.${a}))`,
  });
  const pools = await attachPrices(accessToken, rawPools);
  return pools
    .filter((p) => !p.isDisabled && !config.hiddenSwapPools.has(p.address))
    .sort((x, y) => y.totalLiquidityUSD - x.totalLiquidityUSD);
};

/**
 * Token discovery for the unified trade surface: the max funded balance per
 * token across active (not disabled, funded on both sides) V3 pools. With
 * `pairedWith` set, returns only counterparty tokens of pools containing that
 * token, valued at their counterparty-side balance.
 */
export const getFundedPoolTokenBalances = async (
  accessToken: string,
  pairedWith?: string
): Promise<Map<string, bigint>> => {
  const paired = pairedWith ? normalizeAddress(pairedWith) : undefined;
  const { data } = await cirrus.get(accessToken, `/${PoolV3Table}`, {
    params: {
      isDisabled: "eq.false",
      isPaused: "eq.false",
      select: "address,token0,token1,token0Balance::text,token1Balance::text",
      ...(paired ? { or: `(token0.eq.${paired},token1.eq.${paired})` } : {}),
    },
  });

  const balances = new Map<string, bigint>();
  const bump = (token: string, balance: bigint) => {
    if (balance > (balances.get(token) ?? 0n)) balances.set(token, balance);
  };

  type Row = { address: string; token0: string; token1: string; token0Balance: string; token1Balance: string };
  for (const row of (data as Row[]) ?? []) {
    if (config.hiddenSwapPools.has(row.address)) continue;
    const balance0 = BigInt(row.token0Balance || "0");
    const balance1 = BigInt(row.token1Balance || "0");
    if (balance0 <= 0n || balance1 <= 0n) continue;
    if (paired) {
      bump(row.token0 === paired ? row.token1 : row.token0, row.token0 === paired ? balance1 : balance0);
    } else {
      bump(row.token0, balance0);
      bump(row.token1, balance1);
    }
  }
  return balances;
};

/** Minimal token0/token1 lookup for a set of pools (portfolio valuation) */
export const getPoolTokenPairs = async (
  accessToken: string,
  poolAddresses: string[]
): Promise<Map<string, { token0: string; token1: string }>> => {
  const pairs = new Map<string, { token0: string; token1: string }>();
  if (poolAddresses.length === 0) return pairs;
  const { data } = await cirrus.get(accessToken, `/${PoolV3Table}`, {
    params: {
      address: `in.(${poolAddresses.map(normalizeAddress).join(",")})`,
      select: "address,token0,token1",
    },
  });
  for (const row of (data as { address: string; token0: string; token1: string }[]) ?? []) {
    if (row.token0 && row.token1) pairs.set(row.address, { token0: row.token0, token1: row.token1 });
  }
  return pairs;
};

/**
 * The newest `maxRows` swaps for a token pair across ALL of its V3 pools (every fee
 * tier, either token order), plus the pair's total V3 swap count. Feeds the unified
 * V2+V3 pair history endpoint in swapping.service, which merge-sorts the venues and
 * paginates — hence top-N rather than page/offset here (a correct merged page K needs
 * the top K of each source).
 *
 * Entries use the V2 SwapHistoryEntry shape plus poolAddress/poolName/fee so the
 * table can show which pool each swap executed in. The event's amount0/amount1 are
 * the pool's signed deltas (positive = paid to the pool), so the sign of amount0
 * determines the trade direction. impliedPrice is normalized to tokenB-per-tokenA in
 * the REQUESTED pair order, so rows from pools with flipped token0/token1 ordering
 * still quote the same way.
 */
export const fetchPairSwapHistory = async (
  accessToken: string,
  tokenA: string,
  tokenB: string,
  maxRows: number,
  senderAddress?: string
): Promise<{ entries: SwapHistoryEntry[]; totalCount: number }> => {
  const a = normalizeAddress(tokenA);
  const b = normalizeAddress(tokenB);

  // raw rows rather than getPoolsByPair: history must include disabled pools' past
  // swaps, and the symbols/fee needed here don't require the oracle price pass
  const rawPools = await fetchRawPools(accessToken, {
    or: `(and(token0.eq.${a},token1.eq.${b}),and(token0.eq.${b},token1.eq.${a}))`,
  });
  if (rawPools.length === 0) return { entries: [], totalCount: 0 };
  const poolByAddress = new Map(rawPools.map((p) => [p.address, p]));

  // either side of the trade counts as the user's (the pool pays out to `recipient`)
  const senderFilter = senderAddress
    ? { or: `(sender.eq.${normalizeAddress(senderAddress)},recipient.eq.${normalizeAddress(senderAddress)})` }
    : {};
  const eventFilters = {
    address: `in.(${rawPools.map((p) => p.address).join(",")})`,
    ...senderFilter,
  };

  const [eventsResponse, countResponse] = await Promise.all([
    cirrus.get(accessToken, `/${PoolV3SwapEvent}`, {
      params: {
        ...eventFilters,
        select: POOL_V3_SWAP_HISTORY_SELECT_FIELDS.join(","),
        order: "block_timestamp.desc",
        limit: maxRows.toString(),
      },
    }),
    cirrus.get(accessToken, `/${PoolV3SwapEvent}`, {
      params: { ...eventFilters, select: "count()" },
    }),
  ]);

  const swapEvents = eventsResponse.data;
  const totalCount = countResponse.data?.[0]?.count || 0;
  if (!Array.isArray(swapEvents)) return { entries: [], totalCount: 0 };

  const entries: SwapHistoryEntry[] = (swapEvents as RawV3SwapEvent[]).flatMap((event) => {
    const pool = poolByAddress.get(event.address);
    if (!pool) return [];
    const amount0 = toBigIntOrUndefined(event.amount0) ?? 0n;
    const amount1 = toBigIntOrUndefined(event.amount1) ?? 0n;
    const zeroForOne = amount0 > 0n;
    const amountIn = zeroForOne ? amount0 : amount1;
    const amountOut = -(zeroForOne ? amount1 : amount0);
    const token0Amount = zeroForOne ? amountIn : amountOut;
    const token1Amount = zeroForOne ? amountOut : amountIn;
    // execution price as tokenB per tokenA in the requested order (V2's "TokenB/TokenA")
    const [baseAmount, quoteAmount] =
      pool.token0.address === a ? [token0Amount, token1Amount] : [token1Amount, token0Amount];
    const impliedPrice =
      baseAmount > 0n && quoteAmount > 0n
        ? (Number((quoteAmount * 10n ** 18n) / baseAmount) / 1e18).toFixed(6)
        : "0.00";
    return [{
      id: event.id,
      timestamp: new Date(event.block_timestamp),
      tokenIn: zeroForOne ? pool.token0._symbol : pool.token1._symbol,
      tokenOut: zeroForOne ? pool.token1._symbol : pool.token0._symbol,
      amountIn: amountIn.toString(),
      amountOut: amountOut.toString(),
      impliedPrice,
      sender: event.sender,
      poolAddress: pool.address,
      poolName: `V3 ${Number(pool.fee) / 10000}%`,
      fee: Number(pool.fee),
    }];
  });

  return { entries, totalCount };
};

/**
 * Recent V3 swaps involving a single token across every fee-tier pool that lists it
 * as token0 or token1. Same shape as fetchPairSwapHistory; impliedPrice is raw
 * output-per-input (no pair orientation).
 */
export const fetchTokenSwapHistory = async (
  accessToken: string,
  tokenAddress: string,
  maxRows: number
): Promise<{ entries: SwapHistoryEntry[]; totalCount: number }> => {
  const t = normalizeAddress(tokenAddress);
  const rawPools = await fetchRawPools(accessToken, {
    or: `(token0.eq.${t},token1.eq.${t})`,
  });
  if (rawPools.length === 0) return { entries: [], totalCount: 0 };
  const poolByAddress = new Map(rawPools.map((p) => [p.address, p]));

  const eventFilters = {
    address: `in.(${rawPools.map((p) => p.address).join(",")})`,
  };

  const [eventsResponse, countResponse] = await Promise.all([
    cirrus.get(accessToken, `/${PoolV3SwapEvent}`, {
      params: {
        ...eventFilters,
        select: POOL_V3_SWAP_HISTORY_SELECT_FIELDS.join(","),
        order: "block_timestamp.desc",
        limit: maxRows.toString(),
      },
    }),
    cirrus.get(accessToken, `/${PoolV3SwapEvent}`, {
      params: { ...eventFilters, select: "count()" },
    }),
  ]);

  const swapEvents = eventsResponse.data;
  const totalCount = countResponse.data?.[0]?.count || 0;
  if (!Array.isArray(swapEvents)) return { entries: [], totalCount: 0 };

  const entries: SwapHistoryEntry[] = (swapEvents as RawV3SwapEvent[]).flatMap((event) => {
    const pool = poolByAddress.get(event.address);
    if (!pool) return [];
    const amount0 = toBigIntOrUndefined(event.amount0) ?? 0n;
    const amount1 = toBigIntOrUndefined(event.amount1) ?? 0n;
    const zeroForOne = amount0 > 0n;
    const amountIn = zeroForOne ? amount0 : amount1;
    const amountOut = -(zeroForOne ? amount1 : amount0);
    const impliedPrice =
      amountIn > 0n && amountOut > 0n
        ? (Number((amountOut * 10n ** 18n) / amountIn) / 1e18).toFixed(6)
        : "0.00";
    return [{
      id: event.id,
      timestamp: new Date(event.block_timestamp),
      tokenIn: zeroForOne ? pool.token0._symbol : pool.token1._symbol,
      tokenOut: zeroForOne ? pool.token1._symbol : pool.token0._symbol,
      amountIn: amountIn.toString(),
      amountOut: amountOut.toString(),
      impliedPrice,
      sender: event.sender,
      poolAddress: pool.address,
      poolName: `V3 ${Number(pool.fee) / 10000}%`,
      fee: Number(pool.fee),
    }];
  });

  return { entries, totalCount };
};

/**
 * Liquidity distribution across the price axis (depth-chart data): walk the pool's
 * initialized ticks in order accumulating liquidityNet — the running sum is the active
 * liquidity everywhere inside [tick_i, tick_i+1). Zero-liquidity gaps are omitted.
 * Returns null when the pool doesn't exist.
 */
export const getLiquidityDistribution = async (
  accessToken: string,
  poolAddress: string
): Promise<PoolV3LiquidityDistribution | null> => {
  const [rawPools, ticks] = await Promise.all([
    fetchRawPools(accessToken, { address: `eq.${normalizeAddress(poolAddress)}` }),
    fetchInitializedTicks(accessToken, poolAddress),
  ]);
  const pool = rawPools[0];
  if (!pool) return null;

  const sorted = [...ticks].sort((x, y) => x.tick - y.tick);
  const segments: PoolV3LiquidityDistribution["segments"] = [];
  let running = 0n;
  for (let i = 0; i < sorted.length - 1; i++) {
    running += sorted[i].liquidityNet;
    // ghost/mis-indexed tick rows could push the walk negative — clamp, never emit nonsense
    if (running < 0n) running = 0n;
    if (running > 0n) {
      segments.push({
        tickLower: sorted[i].tick,
        tickUpper: sorted[i + 1].tick,
        liquidity: running.toString(),
      });
    }
  }

  return {
    currentTick: Number(pool.currentTick),
    tickSpacing: Number(pool.tickSpacing),
    liquidity: pool.liquidity,
    segments,
  };
};

const fetchInitializedTicks = async (accessToken: string, poolAddress: string): Promise<v3.TickData[]> => {
  try {
    const data = await cirrusGetAll(accessToken, `/${PoolV3Ticks}`, {
      address: `eq.${normalizeAddress(poolAddress)}`,
      // `initialized` is a struct field inside the value JSONB, not a top-level column,
      // so it cannot be a server-side filter here — filter the fetched rows below.
      select: POOL_V3_TICK_SELECT_FIELDS.join(","),
      // Ghost rows share a tick's key and can share its block; the value tells
      // them apart, and rows equal in all three are interchangeable.
      order: "key.asc,block_number.asc,value.asc",
    });
    // The table can hold ghost rows per tick: zero-valued rows materialized by reads,
    // sometimes in the SAME block as the real write (observed on node5). Keep one row
    // per tick — newest block wins, and within a block a real (initialized) write beats
    // a zeroed ghost. A duplicated initialized tick would otherwise be crossed twice
    // in the swap simulation.
    const betterRow = (a: RawV3Tick, b: RawV3Tick): RawV3Tick => {
      const blockA = Number(a.block_number || 0);
      const blockB = Number(b.block_number || 0);
      if (blockA !== blockB) return blockA > blockB ? a : b;
      if (String(a.initialized) === "true" && String(b.initialized) !== "true") return a;
      if (String(b.initialized) === "true" && String(a.initialized) !== "true") return b;
      return a;
    };
    const newestByTick = new Map<number, RawV3Tick>();
    for (const t of data as RawV3Tick[]) {
      const tick = Number(t.key);
      const prev = newestByTick.get(tick);
      newestByTick.set(tick, prev ? betterRow(prev, t) : t);
    }
    return [...newestByTick.values()]
      .filter((t) => String(t.initialized) === "true" && t.liquidityNet != null)
      .map((t) => ({
        tick: Number(t.key),
        liquidityNet: BigInt(t.liquidityNet),
        // undefined when the indexer mis-serialized the field (a crossed tick's
        // feeGrowthOutside can arrive as {"length":...}); callers gate on this.
        feeGrowthOutside0X128: toBigIntOrUndefined(t.feeGrowthOutside0X128),
        feeGrowthOutside1X128: toBigIntOrUndefined(t.feeGrowthOutside1X128),
      }));
  } catch (err) {
    // A pool that has never been minted into has no rows in its ticks collection
    // table, so Cirrus has not materialized the struct columns (liquidityNet,
    // initialized, ...) yet — they are created lazily on first insert. PostgREST
    // then reports 42703 (undefined_column), or 42P01 (undefined_table) if the
    // table itself has not been created. Either way there are no initialized ticks,
    // which is exactly what an empty tick set means: the swap simply walks none.
    const code = (err as any)?.response?.data?.code;
    if (code === "42703" || code === "42P01") {
      return [];
    }
    throw err;
  }
};

// ============================================================================
// QUOTES
// ============================================================================

export const getQuote = async (
  accessToken: string,
  poolAddress: string,
  zeroForOne: boolean,
  amountSpecified: bigint // > 0 exact input, < 0 exact output
): Promise<PoolV3Quote> => {
  const rawPools = await fetchRawPools(accessToken, { address: `eq.${normalizeAddress(poolAddress)}` });
  const raw = rawPools[0];
  if (!raw) throw new Error(`PoolV3 not found: ${poolAddress}`);
  if (raw.isPaused || raw.isDisabled) throw new Error("Pool is not active");

  const ticks = await fetchInitializedTicks(accessToken, poolAddress);
  const state: v3.PoolQuoteState = {
    sqrtPriceX96: BigInt(raw.sqrtPriceX96),
    currentTick: Number(raw.currentTick),
    liquidity: BigInt(raw.liquidity),
    feePips: BigInt(raw.fee),
    ticks,
  };

  const result = v3.simulateSwap(state, zeroForOne, amountSpecified);

  // price impact: execution price vs pre-swap spot price (token1 per token0)
  let priceImpact = 0;
  if (result.amountIn > 0n && result.amountOut > 0n) {
    const spotWad = v3.sqrtPriceX96ToPriceWad(state.sqrtPriceX96);
    const execWad = zeroForOne
      ? (result.amountOut * 10n ** 18n) / result.amountIn
      : (result.amountIn * 10n ** 18n) / result.amountOut;
    const spot = Number(spotWad) / 1e18;
    const exec = Number(execWad) / 1e18;
    if (spot > 0) priceImpact = Math.abs((exec - spot) / spot) * 100;
  }

  return {
    poolAddress: raw.address,
    zeroForOne,
    exactOut: amountSpecified < 0n,
    amountIn: result.amountIn.toString(),
    amountOut: result.amountOut.toString(),
    feeAmount: result.feeAmount.toString(),
    fee: Number(raw.fee),
    sqrtPriceX96After: result.sqrtPriceX96After.toString(),
    tickAfter: result.tickAfter,
    priceImpact,
    partialFill: result.partialFill,
  };
};

// ============================================================================
// POSITIONS
// ============================================================================

/** A position row plus its addressing mode, normalized to the RawV3Position shape so the
 *  NFT (manager) and legacy (direct) sources share one enrichment pass */
interface PositionSourceRow extends RawV3Position {
  kind: "nft" | "legacy";
  tokenId?: string;
  /** the PositionManagerV3 (ERC-721 collection) address, NFT rows only — lets the UI
   *  link a position row to its NFT detail page */
  manager?: string;
}

/** Positions held directly on pools (pre-manager "legacy" positions) */
const fetchLegacyPositionRows = async (
  accessToken: string,
  owner: string,
  poolAddress?: string
): Promise<PositionSourceRow[]> => {
  const params: Record<string, string> = {
    key: `eq.${owner}`,
    select: POOL_V3_POSITION_SELECT_FIELDS.join(","),
  };
  if (poolAddress) params.address = `eq.${poolAddress}`;

  try {
    const { data } = await cirrus.get(accessToken, `/${PoolV3Positions}`, { params });
    return ((data as RawV3Position[]) ?? []).map((row) => ({ ...row, kind: "legacy" as const }));
  } catch (err) {
    if (isMissingTableError(err)) return [];
    throw err;
  }
};

/** Positions held as PositionManagerV3 NFTs: the user's tokenIds (from the ERC-721
 *  _owners table) joined to the manager's ManagedPosition structs. The rows are recast
 *  to the pool-position shape — the manager's per-token feeGrowthInside snapshots obey
 *  the same delta math as a direct position's, so enrichment is identical. */
const fetchManagedPositionRows = async (
  accessToken: string,
  owner: string,
  poolAddress?: string
): Promise<PositionSourceRow[]> => {
  if (!config.positionManagerV3) return [];
  const manager = normalizeAddress(config.positionManagerV3);

  interface RawManagedPosition {
    key: string; // tokenId
    pool: string;
    tickLower: string;
    tickUpper: string;
    liquidity: string;
    tokensOwed0: string;
    tokensOwed1: string;
    feeGrowthInside0LastX128: string | null;
    feeGrowthInside1LastX128: string | null;
  }

  try {
    // the _owners value column (a mapping's address value) is JSON-typed — the equality
    // filter needs a JSON string literal (eq."<addr>")
    const { data: ownerRows } = await cirrus.get(accessToken, `/${PositionManagerV3Owners}`, {
      params: {
        address: `eq.${manager}`,
        select: "tokenId:key",
        value: `eq."${owner}"`,
      },
    });
    const tokenIds = [...new Set(((ownerRows as { tokenId: string | number }[]) ?? []).map((r) => String(r.tokenId)))];
    if (tokenIds.length === 0) return [];

    const { data } = await cirrus.get(accessToken, `/${PositionManagerV3Positions}`, {
      params: {
        address: `eq.${manager}`,
        key: `in.(${tokenIds.join(",")})`,
        select: POSITION_MANAGER_POSITION_SELECT_FIELDS.join(","),
      },
    });

    return ((data as RawManagedPosition[]) ?? [])
      .filter((row) => row.pool && !/^0+$/.test(row.pool)) // burned positions keep a zeroed struct row
      .map((row) => ({
        address: normalizeAddress(row.pool),
        key: owner,
        key2: row.tickLower,
        key3: row.tickUpper,
        liquidity: row.liquidity,
        tokensOwed0: row.tokensOwed0,
        tokensOwed1: row.tokensOwed1,
        feeGrowthInside0LastX128: row.feeGrowthInside0LastX128,
        feeGrowthInside1LastX128: row.feeGrowthInside1LastX128,
        kind: "nft" as const,
        tokenId: String(row.key),
        manager,
      }))
      .filter((row) => !poolAddress || row.address === poolAddress);
  } catch (err) {
    if (isMissingTableError(err)) return [];
    throw err;
  }
};

export const getPositions = async (
  accessToken: string,
  owner: string,
  poolAddress?: string
): Promise<PoolV3Position[]> => {
  const ownerAddr = normalizeAddress(owner);
  const poolFilter = poolAddress ? normalizeAddress(poolAddress) : undefined;
  const [managedRows, legacyRows] = await Promise.all([
    fetchManagedPositionRows(accessToken, ownerAddr, poolFilter),
    fetchLegacyPositionRows(accessToken, ownerAddr, poolFilter),
  ]);

  const rows = [...managedRows, ...legacyRows].filter(
    (r) => BigInt(r.liquidity ?? "0") > 0n || BigInt(r.tokensOwed0 ?? "0") > 0n || BigInt(r.tokensOwed1 ?? "0") > 0n
  );
  if (rows.length === 0) return [];

  // pool + tick state for amount and pending-fee computation
  const poolAddresses = [...new Set(rows.map((r) => r.address))];
  // Only pools from the configured current factory count toward portfolio value.
  const rawPools = await fetchRawPools(accessToken, { address: `in.(${poolAddresses.join(",")})` });
  const poolByAddress = new Map(rawPools.map((p) => [p.address, p]));
  const ticksByPool = new Map<string, Map<number, v3.TickData>>();
  for (const addr of poolAddresses) {
    const ticks = await fetchInitializedTicks(accessToken, addr);
    ticksByPool.set(addr, new Map(ticks.map((t) => [t.tick, t])));
  }

  // fee income + prices for the per-position APY estimate
  const tokenAddresses = [...new Set(rawPools.flatMap((p) => [p.token0.address, p.token1.address]))];
  const [swaps24hByPool, priceMap] = await Promise.all([
    fetchSwaps24h(accessToken, poolAddresses, Date.now() - APY_WINDOW_MS),
    getOraclePrices(accessToken, {
      select: "asset:key,price:value::text",
      key: `in.(${tokenAddresses.join(",")})`,
    }),
  ]);

  return rows.flatMap((row) => {
    const pool = poolByAddress.get(row.address);
    if (!pool) return [];
    const tickLower = Number(row.key2);
    const tickUpper = Number(row.key3);
    const liquidity = BigInt(row.liquidity);
    const { amount0, amount1 } = v3.getAmountsForLiquidity(
      BigInt(pool.sqrtPriceX96),
      Number(pool.currentTick),
      tickLower,
      tickUpper,
      liquidity,
      false
    );

    // Pending (unrealized) fees — the contract's Tick.getFeeGrowthInside + Position.update
    // math. Only computed when EVERY fee-growth input is readable: the indexer mis-serializes
    // feeGrowthOutside / feeGrowthInsideLast for some ticks/positions (the {"length":...}
    // form), so any input may be unavailable. When it is, we do NOT fabricate a number —
    // pending stays 0 and the fees are surfaced via "Collect fees" (which pokes the position
    // and realizes them into the clean tokensOwed).
    const lowerTick = ticksByPool.get(row.address)?.get(tickLower);
    const upperTick = ticksByPool.get(row.address)?.get(tickUpper);
    const feeGrowthInputs = [
      toBigIntOrUndefined(pool.feeGrowthGlobal0X128),
      toBigIntOrUndefined(pool.feeGrowthGlobal1X128),
      lowerTick?.feeGrowthOutside0X128,
      lowerTick?.feeGrowthOutside1X128,
      upperTick?.feeGrowthOutside0X128,
      upperTick?.feeGrowthOutside1X128,
      toBigIntOrUndefined(row.feeGrowthInside0LastX128),
      toBigIntOrUndefined(row.feeGrowthInside1LastX128),
    ];
    let pending0 = 0n;
    let pending1 = 0n;
    if (feeGrowthInputs.every((v) => v !== undefined)) {
      const [g0, g1, lo0, lo1, up0, up1, last0, last1] = feeGrowthInputs as bigint[];
      const { inside0, inside1 } = v3.getFeeGrowthInside(
        Number(pool.currentTick), tickLower, tickUpper, g0, g1, lo0, lo1, up0, up1
      );
      pending0 = v3.pendingFees(liquidity, inside0, last0);
      pending1 = v3.pendingFees(liquidity, inside1, last1);
    }

    // Estimated fee APY: what this position's liquidity would have earned from the
    // window's swaps — each swap's LP fee scaled by the position's share of the in-range
    // liquidity AT THAT SWAP (see attributableInputs), annualized over the position's
    // value. Not its share of today's liquidity: once other LPs withdraw, that share
    // climbs and would credit the position with fees it never earned. Out-of-range
    // positions earn nothing until the price re-enters the range.
    const inRange = Number(pool.currentTick) >= tickLower && Number(pool.currentTick) < tickUpper;
    const displayPrices = withPoolDerivedPrices(priceMap, pool);
    const positionValueUsd =
      usdAmount(displayPrices, pool.token0.address, amount0.toString()) +
      usdAmount(displayPrices, pool.token1.address, amount1.toString());
    const apy =
      inRange && poolTvlUSD(pool, displayPrices) >= V3_POOL_APY_MIN_TVL_USD
        ? annualizedFeeYield(
            lpFees24hUSD(
              pool,
              inputsUSD(pool, displayPrices, attributableInputs(swaps24hByPool.get(row.address) ?? [], liquidity)),
            ),
            positionValueUsd,
          )
        : 0;

    return [
      {
        poolAddress: row.address,
        owner: row.key,
        kind: row.kind,
        ...(row.tokenId !== undefined ? { tokenId: row.tokenId } : {}),
        ...(row.manager !== undefined ? { manager: row.manager } : {}),
        tickLower,
        tickUpper,
        liquidity: row.liquidity,
        amount0: amount0.toString(),
        amount1: amount1.toString(),
        tokensOwed0: row.tokensOwed0,
        tokensOwed1: row.tokensOwed1,
        pendingFees0: pending0.toString(),
        pendingFees1: pending1.toString(),
        inRange,
        priceLowerWad: v3.sqrtPriceX96ToPriceWad(v3.getSqrtRatioAtTick(tickLower)).toString(),
        priceUpperWad: v3.sqrtPriceX96ToPriceWad(v3.getSqrtRatioAtTick(tickUpper)).toString(),
        valueUsd: positionValueUsd,
        apy,
      },
    ];
  });
};

/** Mint preview: token amounts for a liquidity value (or liquidity for token amounts) */
export const getAmountsForLiquidity = async (
  accessToken: string,
  poolAddress: string,
  tickLower: number,
  tickUpper: number,
  liquidity?: bigint,
  amount0Desired?: bigint,
  amount1Desired?: bigint
): Promise<PoolV3AmountsPreview> => {
  const rawPools = await fetchRawPools(accessToken, { address: `eq.${normalizeAddress(poolAddress)}` });
  const raw = rawPools[0];
  if (!raw) throw new Error(`PoolV3 not found: ${poolAddress}`);

  const sqrtPrice = BigInt(raw.sqrtPriceX96);
  const currentTick = Number(raw.currentTick);

  // Derive liquidity. When the caller specifies BOTH token amounts we take the canonical
  // min() (largest L that fits within both). When only ONE is specified — the usual UI
  // flow, where the user types one token and the other is computed — we derive L from that
  // single amount; min()-ing against the unspecified (zero) side would wrongly collapse an
  // in-range position's liquidity to 0.
  let liq = liquidity ?? 0n;
  if (liq === 0n) {
    const a0 = amount0Desired ?? 0n;
    const a1 = amount1Desired ?? 0n;
    if (a0 > 0n && a1 > 0n) {
      liq = v3.getLiquidityForAmounts(sqrtPrice, tickLower, tickUpper, a0, a1);
    } else if (a0 > 0n) {
      liq = v3.getLiquidityForAmount0(sqrtPrice, tickLower, tickUpper, a0);
    } else if (a1 > 0n) {
      liq = v3.getLiquidityForAmount1(sqrtPrice, tickLower, tickUpper, a1);
    }
  }
  const { amount0, amount1 } = v3.getAmountsForLiquidity(sqrtPrice, currentTick, tickLower, tickUpper, liq, true);
  return {
    amount0: amount0.toString(),
    amount1: amount1.toString(),
    liquidity: liq.toString(),
    tickLower,
    tickUpper,
  };
};

// ============================================================================
// WRITE OPERATIONS
// ============================================================================

const fetchPoolTokens = async (
  accessToken: string,
  poolAddress: string
): Promise<{ token0: string; token1: string }> => {
  const { data } = await cirrus.get(accessToken, `/${PoolV3Table}`, {
    params: {
      address: `eq.${normalizeAddress(poolAddress)}`,
      select: "token0,token1",
    },
  });
  const row = data?.[0];
  if (!row) throw new Error(`PoolV3 not found: ${poolAddress}`);
  return { token0: row.token0, token1: row.token1 };
};

/**
 * The price limit for a swap that names none ("0" = contract default): the pool's
 * outermost initialized tick instead of the tick-domain edge. Beyond that tick
 * liquidity is zero, so the fill is identical either way — but the edge default lets a
 * draining swap pin the price at ~2^±128 ("infinity"), where no position can ever be in
 * range and the drained token can never be re-deposited. This is the same layer that
 * owns the 0-default in canonical Uniswap (SwapRouter); explicit limits pass through.
 * Also returns the ticks it read, for callers that simulate the swap.
 */
const defaultSwapPriceLimit = async (
  accessToken: string,
  raw: RawV3Pool,
  zeroForOne: boolean
): Promise<{ clamped: bigint; ticks: v3.TickData[] }> => {
  const ticks = await fetchInitializedTicks(accessToken, raw.address);
  const clamped = v3.clampedPriceLimit(ticks, zeroForOne);
  if (clamped === null) throw new Error("Pool has no liquidity");
  if (zeroForOne ? clamped >= BigInt(raw.sqrtPriceX96) : clamped <= BigInt(raw.sqrtPriceX96)) {
    // would fail the contract's SPL require: every initialized tick is behind the price
    const outSymbol = zeroForOne ? raw.token1._symbol : raw.token0._symbol;
    throw new Error(
      `No ${outSymbol} available: the pool's liquidity is entirely ${zeroForOne ? "above" : "below"} the current price`
    );
  }
  return { clamped, ticks };
};

/**
 * A current-factory pool's swap step for tokenIn -> tokenOut, for a TokenRouter route:
 * its direction and the default price limit. null when the address is not a V3 pool
 * recorded by the configured factory (the router only accepts those).
 */
export const getRouteSwapStep = async (
  accessToken: string,
  poolAddress: string,
  tokenIn: string,
  tokenOut: string
): Promise<{ zeroForOne: boolean; sqrtPriceLimitX96: string } | null> => {
  const raw = (await fetchRawPools(accessToken, { address: `eq.${normalizeAddress(poolAddress)}` }))[0];
  if (!raw) return null;
  const zeroForOne = raw.token0.address === tokenIn;
  if (!zeroForOne && raw.token1.address !== tokenIn) throw new Error(`Token ${tokenIn} not found in pool ${raw.address}`);
  if ((zeroForOne ? raw.token1.address : raw.token0.address) !== tokenOut) {
    throw new Error(`Token ${tokenOut} not found in pool ${raw.address}`);
  }
  const { clamped } = await defaultSwapPriceLimit(accessToken, raw, zeroForOne);
  return { zeroForOne, sqrtPriceLimitX96: clamped.toString() };
};

export const swap = async (
  accessToken: string,
  params: PoolV3SwapParams,
  userAddress: string
): Promise<TransactionResponse> => {
  const { poolAddress, zeroForOne, amountSpecified, amountLimit } = params;
  const rawPools = await fetchRawPools(accessToken, { address: `eq.${normalizeAddress(poolAddress)}` });
  const raw = rawPools[0];
  if (!raw) throw new Error(`PoolV3 not found: ${poolAddress}`);
  const inputToken = zeroForOne ? raw.token0.address : raw.token1.address;

  const specified = BigInt(amountSpecified);
  // exact input: approve the input amount; exact output: approve the max input (amountLimit)
  const approvalAmount = specified > 0n ? specified.toString() : amountLimit;

  let sqrtPriceLimitX96 = params.sqrtPriceLimitX96;
  if (!sqrtPriceLimitX96 || sqrtPriceLimitX96 === "0") {
    const { clamped, ticks } = await defaultSwapPriceLimit(accessToken, raw, zeroForOne);
    sqrtPriceLimitX96 = clamped.toString();

    // Exact output with no explicit limit means full fill (canonical SwapRouter
    // semantics): the contract's amountLimit guard is a max-INPUT bound, which a partial
    // fill passes ever more easily as delivery shrinks — under-delivery of the requested
    // output can only be rejected here, before submission.
    if (specified < 0n) {
      const result = v3.simulateSwap(
        {
          sqrtPriceX96: BigInt(raw.sqrtPriceX96),
          currentTick: Number(raw.currentTick),
          liquidity: BigInt(raw.liquidity),
          feePips: BigInt(raw.fee),
          ticks,
        },
        zeroForOne,
        specified,
        clamped
      );
      if (result.partialFill) {
        throw new Error(
          `Insufficient liquidity: the pool can deliver ${result.amountOut} of the ${-specified} requested`
        );
      }
    }
  }

  const tx = await buildFunctionTx(
    [
      approvalTx(inputToken, poolAddress, approvalAmount),
      {
        contractName: "PoolV3",
        contractAddress: poolAddress,
        method: "swap",
        args: {
          recipient: userAddress,
          zeroForOne,
          amountSpecified,
          sqrtPriceLimitX96,
          amountLimit,
          deadline: deadline(),
        },
      },
    ],
    userAddress,
    accessToken
  );
  return executeTransaction(accessToken, tx);
};

const requirePositionManager = (): string => {
  if (!config.positionManagerV3) {
    // Deployment-ordering guard: the manager is deployed once per network and configured
    // afterwards (defaultPositionManagerV3For / POSITION_MANAGER_V3). Until then V3
    // position writes are unavailable by design — surface that as a 503, not a bug-500.
    const err = new Error(
      "V3 position manager is not configured on this network — deploy PositionManagerV3 and set POSITION_MANAGER_V3 (or defaultPositionManagerV3For)"
    );
    (err as any).statusCode = 503;
    throw err;
  }
  return config.positionManagerV3;
};

export const getPositionManagerMetadata = () => ({
  positionManagerAddress: normalizeAddress(requirePositionManager()),
});

/** The position NFT for a tokenId, resolved against the network's singleton manager —
 *  lets the UI address a position as /v3-liquidity/:tokenId with no manager in the URL */
export const getPositionNFTItem = async (accessToken: string, tokenId: string) => {
  const manager = requirePositionManager();
  return getNFTItem(accessToken, manager, tokenId);
};

const positionManagerTx = (method: string, args: Record<string, unknown>) => ({
  contractName: "PositionManagerV3",
  contractAddress: requirePositionManager(),
  method,
  args,
});

/**
 * Mint a position NFT via PositionManagerV3 (the only mint path — positions created
 * here are ERC-721 tokens). The manager computes liquidity from the desired amounts
 * and pulls EXACTLY the pool-computed deposit from the caller, so the approvals are
 * ceilings, not transfers.
 */
export const mint = async (
  accessToken: string,
  params: PoolV3MintParams,
  userAddress: string
): Promise<TransactionResponse> => {
  requirePositionManager();
  const { poolAddress, tickLower, tickUpper } = params;

  // Back-compat: pre-NFT clients (stale SPA bundles, scripts on the old contract) send
  // {liquidity, amount0Max, amount1Max}. Convert liquidity to desired amounts with the
  // same pool math the old direct-mint path used, capped at the client's ceilings so the
  // manager can never pull more than the caller authorized. Remove once stale bundles age out.
  let { amount0Desired, amount1Desired } = params;
  if (amount0Desired === undefined || amount1Desired === undefined) {
    const minWei = (a: string, b: string) => (BigInt(a) < BigInt(b) ? a : b);
    const preview = await getAmountsForLiquidity(
      accessToken, poolAddress, tickLower, tickUpper, BigInt(params.liquidity ?? "0")
    );
    amount0Desired = minWei(preview.amount0, params.amount0Max ?? preview.amount0);
    amount1Desired = minWei(preview.amount1, params.amount1Max ?? preview.amount1);
  }

  const { token0, token1 } = await fetchPoolTokens(accessToken, poolAddress);

  const txs = [];
  if (BigInt(amount0Desired) > 0n) txs.push(approvalTx(token0, config.positionManagerV3, amount0Desired));
  if (BigInt(amount1Desired) > 0n) txs.push(approvalTx(token1, config.positionManagerV3, amount1Desired));
  txs.push(
    positionManagerTx("mint", {
      pool: normalizeAddress(poolAddress),
      tickLower,
      tickUpper,
      amount0Desired,
      amount1Desired,
      amount0Min: params.amount0Min ?? "0",
      amount1Min: params.amount1Min ?? "0",
      recipient: userAddress,
      deadline: deadline(),
    })
  );

  const tx = await buildFunctionTx(txs, userAddress, accessToken);
  return executeTransaction(accessToken, tx);
};

/** Add liquidity to an existing position NFT (same range; fees accrue to the holder) */
export const increaseLiquidity = async (
  accessToken: string,
  params: PoolV3IncreaseParams,
  userAddress: string
): Promise<TransactionResponse> => {
  const manager = normalizeAddress(requirePositionManager());
  const { tokenId, amount0Desired, amount1Desired } = params;

  // resolve the position's pool for the token approvals
  const { data } = await cirrus.get(accessToken, `/${PositionManagerV3Positions}`, {
    params: { address: `eq.${manager}`, key: `eq.${tokenId}`, select: "pool:value->>pool" },
  });
  const pool = data?.[0]?.pool;
  if (!pool || /^0+$/.test(pool)) throw new Error(`Position not found: tokenId ${tokenId}`);
  const { token0, token1 } = await fetchPoolTokens(accessToken, pool);

  const txs = [];
  if (BigInt(amount0Desired) > 0n) txs.push(approvalTx(token0, config.positionManagerV3, amount0Desired));
  if (BigInt(amount1Desired) > 0n) txs.push(approvalTx(token1, config.positionManagerV3, amount1Desired));
  txs.push(
    positionManagerTx("increaseLiquidity", {
      tokenId,
      amount0Desired,
      amount1Desired,
      amount0Min: params.amount0Min ?? "0",
      amount1Min: params.amount1Min ?? "0",
      deadline: deadline(),
    })
  );

  const tx = await buildFunctionTx(txs, userAddress, accessToken);
  return executeTransaction(accessToken, tx);
};

const MAX_COLLECT = (2n ** 128n).toString();

export const burn = async (
  accessToken: string,
  params: PoolV3BurnParams,
  userAddress: string
): Promise<TransactionResponse> => {
  // NFT path: the position is addressed by its manager tokenId; ownership/approval is
  // enforced on-chain by the manager (isAuthorizedForToken)
  if (params.tokenId !== undefined) {
    const txs: any[] = [
      positionManagerTx("decreaseLiquidity", {
        tokenId: params.tokenId,
        liquidity: params.liquidity,
        amount0Min: params.amount0Min ?? "0",
        amount1Min: params.amount1Min ?? "0",
        deadline: deadline(),
      }),
    ];
    if (params.collect) {
      txs.push(
        positionManagerTx("collect", {
          tokenId: params.tokenId,
          recipient: userAddress,
          amount0Max: MAX_COLLECT,
          amount1Max: MAX_COLLECT,
        })
      );
    }
    const tx = await buildFunctionTx(txs, userAddress, accessToken);
    return executeTransaction(accessToken, tx);
  }

  // legacy path: positions held directly on the pool (pre-manager)
  const { poolAddress, tickLower, tickUpper, liquidity, collect } = params;
  if (!poolAddress || tickLower === undefined || tickUpper === undefined) {
    throw new Error("poolAddress, tickLower and tickUpper are required for legacy positions");
  }
  await assertLegacyPosition(accessToken, poolAddress, userAddress, tickLower, tickUpper);

  const txs: any[] = [
    {
      contractName: "PoolV3",
      contractAddress: poolAddress,
      method: "burn",
      args: { tickLower, tickUpper, amount: liquidity, deadline: deadline() },
    },
  ];
  if (collect) {
    txs.push({
      contractName: "PoolV3",
      contractAddress: poolAddress,
      method: "collect",
      args: {
        recipient: userAddress,
        tickLower,
        tickUpper,
        amount0Requested: MAX_COLLECT,
        amount1Requested: MAX_COLLECT,
      },
    });
  }

  const tx = await buildFunctionTx(txs, userAddress, accessToken);
  return executeTransaction(accessToken, tx);
};

/** A position addressed by pool + ticks must be a direct (legacy) pool position of the
 *  caller. NFT positions surface from GET /positions with the same pool/ticks fields, so
 *  a stale client can plausibly address one the legacy way — but the pool-level position
 *  belongs to the manager, not the user, so the on-chain call would revert opaquely.
 *  Fail fast with an actionable error instead. */
const assertLegacyPosition = async (
  accessToken: string,
  poolAddress: string,
  owner: string,
  tickLower: number,
  tickUpper: number
): Promise<void> => {
  try {
    const { data } = await cirrus.get(accessToken, `/${PoolV3Positions}`, {
      params: {
        address: `eq.${normalizeAddress(poolAddress)}`,
        key: `eq.${normalizeAddress(owner)}`,
        key2: `eq.${tickLower}`,
        key3: `eq.${tickUpper}`,
        select: "key",
      },
    });
    if (((data as unknown[]) ?? []).length > 0) return;
  } catch (err) {
    if (!isMissingTableError(err)) throw err;
  }
  const managed = await fetchManagedPositionRows(accessToken, normalizeAddress(owner), normalizeAddress(poolAddress));
  const match = managed.find((r) => Number(r.key2) === tickLower && Number(r.key3) === tickUpper);
  const err = new Error(
    match
      ? `This position is held as a position NFT (tokenId ${match.tokenId}) and must be addressed by tokenId — if you're seeing this in the app, refresh to load the latest version`
      : "No position found for this pool and tick range"
  );
  (err as any).statusCode = match ? 400 : 404;
  throw err;
};

/** True when the owner's position currently holds liquidity (poke-able). */
const positionHasLiquidity = async (
  accessToken: string,
  poolAddress: string,
  owner: string,
  tickLower: number,
  tickUpper: number
): Promise<boolean> => {
  try {
    const { data } = await cirrus.get(accessToken, `/${PoolV3Positions}`, {
      params: {
        address: `eq.${normalizeAddress(poolAddress)}`,
        key: `eq.${normalizeAddress(owner)}`,
        key2: `eq.${tickLower}`,
        key3: `eq.${tickUpper}`,
        select: "liquidity:value->>liquidity",
      },
    });
    return BigInt(data?.[0]?.liquidity ?? "0") > 0n;
  } catch {
    return false;
  }
};

export const collect = async (
  accessToken: string,
  params: PoolV3CollectParams,
  userAddress: string
): Promise<TransactionResponse> => {
  // NFT path: PositionManagerV3.collect pokes the pool internally (when the position has
  // liquidity) before computing the payable amounts, so a single call suffices
  if (params.tokenId !== undefined) {
    const tx = await buildFunctionTx(
      [
        positionManagerTx("collect", {
          tokenId: params.tokenId,
          recipient: userAddress,
          amount0Max: params.amount0Requested ?? MAX_COLLECT,
          amount1Max: params.amount1Requested ?? MAX_COLLECT,
        }),
      ],
      userAddress,
      accessToken
    );
    return executeTransaction(accessToken, tx);
  }

  // legacy path: positions held directly on the pool (pre-manager)
  const { poolAddress, tickLower, tickUpper, amount0Requested, amount1Requested } = params;
  if (!poolAddress || tickLower === undefined || tickUpper === undefined) {
    throw new Error("poolAddress, tickLower and tickUpper are required for legacy positions");
  }
  await assertLegacyPosition(accessToken, poolAddress, userAddress, tickLower, tickUpper);

  // fees accrue to tokensOwed only when the position is touched; poke (burn 0)
  // before collecting so pending fees are realized — canonical periphery behavior.
  // A poke on a zero-liquidity position would revert 'NP', so gate on liquidity.
  const txs: any[] = [];
  if (await positionHasLiquidity(accessToken, poolAddress, userAddress, tickLower, tickUpper)) {
    txs.push({
      contractName: "PoolV3",
      contractAddress: poolAddress,
      method: "burn",
      args: { tickLower, tickUpper, amount: "0", deadline: deadline() },
    });
  }

  txs.push({
    contractName: "PoolV3",
    contractAddress: poolAddress,
    method: "collect",
    args: {
      recipient: userAddress,
      tickLower,
      tickUpper,
      amount0Requested: amount0Requested ?? MAX_COLLECT,
      amount1Requested: amount1Requested ?? MAX_COLLECT,
    },
  });

  const tx = await buildFunctionTx(txs, userAddress, accessToken);
  return executeTransaction(accessToken, tx);
};

/** Admin: create a pool via the factory (owner is AdminRegistry — may surface a governance vote) */
/** Resolve each token's decimals from the Token table (defaults to 18 if unset). */
const fetchTokenDecimals = async (
  accessToken: string,
  addresses: string[]
): Promise<Map<string, number>> => {
  const addrs = addresses.map(normalizeAddress);
  const { data } = await cirrus.get(accessToken, `/BlockApps-Token`, {
    params: { address: `in.(${addrs.join(",")})`, select: "address,customDecimals" },
  });
  const map = new Map<string, number>();
  for (const row of (data as { address: string; customDecimals: number | null }[]) ?? []) {
    map.set(row.address, row.customDecimals ?? 18);
  }
  return map;
};

export const createPool = async (
  accessToken: string,
  params: PoolV3CreateParams,
  userAddress: string
): Promise<TransactionResponse> => {
  if (!config.poolV3Factory) throw new Error("POOL_V3_FACTORY is not configured");

  // Accept either an explicit Q64.96 sqrt price or a human-readable price (converted here
  // using each token's decimals). The pool orders tokens as passed: tokenA=token0,
  // tokenB=token1, so `price` is token1-per-token0 (tokenB per tokenA).
  let initialSqrtPriceX96 = params.initialSqrtPriceX96;
  if (!initialSqrtPriceX96) {
    if (!params.price) throw new Error("Either price or initialSqrtPriceX96 is required");
    const decimals = await fetchTokenDecimals(accessToken, [params.tokenA, params.tokenB]);
    const dec0 = decimals.get(normalizeAddress(params.tokenA));
    const dec1 = decimals.get(normalizeAddress(params.tokenB));
    if (dec0 === undefined || dec1 === undefined) {
      throw new Error("Could not resolve token decimals — are both tokens indexed?");
    }
    initialSqrtPriceX96 = v3.priceToSqrtPriceX96(params.price, dec0, dec1).toString();
  }

  const tx = await buildFunctionTx(
    [
      await governedInput(accessToken, {
        contractName: "PoolV3Factory",
        contractAddress: config.poolV3Factory,
        method: "createPoolV3",
        args: {
          tokenA: normalizeAddress(params.tokenA),
          tokenB: normalizeAddress(params.tokenB),
          fee: params.fee,
          initialSqrtPriceX96,
        },
      }),
    ],
    userAddress,
    accessToken
  );
  return executeTransaction(accessToken, tx);
};
