/**
 * Unified trade service — the thin composition layer over the two domain
 * services: swapping.service (V2 constant-product + stable pools) and
 * poolV3.service (V3 concentrated liquidity). It discovers candidates through
 * them, normalizes everything into the TradePool/TradeQuote shapes, fans out
 * exact quotes, and dispatches execution — but owns no pool-type-specific
 * queries or math itself (those live in the domain services and the
 * poolV2Math/stablePoolMath/poolV3Math helpers). With a TokenRouter configured
 * it also composes two-hop routes through a hub token (token -> hub -> token)
 * out of the same direct pools, quoted hop by hop and executed in one call.
 */
import { getV2QuoteExactIn, getV2QuoteExactOut } from "../helpers/poolV2Math.helper";
import {
  fetchTokenMetadata,
  fetchPoolTokenAddresses,
  fetchPoolCoins,
  fetchFactoryPools,
  resolveCoinIndex,
  buildSwapToken,
  buildTokenApprovalTx,
  getTokenBalance,
} from "../helpers/swapping.helper";
import { getOraclePrices } from "./oracle.service";
import * as config from "../../config/config";
import { ROUTE_ACTION, TRADE_ROUTE_ID_PATTERN, TRADE_ROUTE_ID_PREFIX } from "../../config/swapConstants";
import { buildFunctionTx } from "../../utils/txBuilder";
import { executeTransaction } from "../../utils/txHelper";
import { RouteStepData } from "../../types/types";
import {
  swap as executeV2Swap,
  exchangeMultiToken,
  getStableQuote,
  getSwapableTokens,
  getSwapableTokenPairs,
  getPairSwapHistory,
  getTokenSwapHistory,
  getPairPoolCandidates,
  PairPoolCandidate,
} from "./swapping.service";
import {
  getPoolsByPair as getV3PoolsByPair,
  getQuote as getV3Quote,
  swap as executeV3Swap,
  getFundedPoolTokenBalances as getV3FundedTokenBalances,
  getPoolTokenPairs as getV3PoolTokenPairs,
  getRouteSwapStep as getV3RouteSwapStep,
} from "./poolV3.service";
import {
  RawToken,
  TradePool,
  TradePoolSide,
  TradeQuote,
  TradeQuoteResponse,
  TradeRouteLeg,
  TradeSwapParams,
  TransactionResponse,
  SwapHistoryResponse,
  SwapToken,
} from "@strato/shared-types";

const WAD = 10n ** 18n;
const ACTIVE_TOKEN_STATUS = "2";
export const TRADE_DEADLINE_SECONDS = 300;

const normalizeAddress = (address: string): string => address.toLowerCase().replace(/^0x/, "");

// ============================================================================
// READ DELEGATES (pair history lives in swapping.service, which merges venues)
// ============================================================================

export const getTradeHistory = (
  accessToken: string,
  tokenA: string,
  tokenB: string,
  page?: number,
  limit?: number,
  sender?: string
): Promise<SwapHistoryResponse> => getPairSwapHistory(accessToken, tokenA, tokenB, page, limit, sender);

export const getTradeTokenHistory = (
  accessToken: string,
  tokenAddress: string,
  page?: number,
  limit?: number
): Promise<SwapHistoryResponse> => getTokenSwapHistory(accessToken, tokenAddress, page, limit);

// ============================================================================
// TOKEN LISTS
// V2/stable token discovery comes from swapping.service, V3 balances from
// poolV3.service; tokens only tradable on V3 pools are merged in here.
// ============================================================================

/**
 * Merge externally-discovered token balances into a token list: existing
 * entries with an empty pool balance pick it up, unknown tokens are fetched
 * (metadata + oracle price) and added.
 */
const mergeTokenBalances = async (
  accessToken: string,
  tokenMap: Map<string, SwapToken>,
  balances: Map<string, bigint>,
  userAddress: string
): Promise<void> => {
  for (const [addr, balance] of balances) {
    const existing = tokenMap.get(addr);
    if (existing && BigInt(existing.poolBalance || "0") === 0n) {
      tokenMap.set(addr, { ...existing, poolBalance: balance.toString() });
    }
  }

  const missing = [...balances.keys()].filter((addr) => !tokenMap.has(addr));
  if (missing.length === 0) return;

  const [metadata, prices] = await Promise.all([
    fetchTokenMetadata(accessToken, missing, userAddress),
    getOraclePrices(accessToken, {
      select: "asset:key,price:value::text",
      key: `in.(${missing.join(",")})`,
    }),
  ]);

  for (const addr of missing) {
    const raw = metadata.get(addr);
    if (!raw || raw.status !== ACTIVE_TOKEN_STATUS) continue;
    tokenMap.set(
      addr,
      buildSwapToken(
        raw,
        prices.get(addr) || "0",
        balances.get(addr)!.toString(),
        getTokenBalance(raw, userAddress)
      )
    );
  }
};

export const getTradeTokens = async (accessToken: string, userAddress: string): Promise<SwapToken[]> => {
  const [tokens, v3Balances] = await Promise.all([
    getSwapableTokens(accessToken, userAddress),
    getV3FundedTokenBalances(accessToken),
  ]);

  const tokenMap = new Map(tokens.map((t) => [t.address, t]));
  await mergeTokenBalances(accessToken, tokenMap, v3Balances, userAddress);
  return [...tokenMap.values()];
};

export const getTradePairableTokens = async (
  accessToken: string,
  tokenAddress: string,
  userAddress: string
): Promise<SwapToken[]> => {
  const [tokens, v3Balances] = await Promise.all([
    getSwapableTokenPairs(accessToken, tokenAddress, userAddress),
    getV3FundedTokenBalances(accessToken, tokenAddress),
  ]);

  const tokenMap = new Map(tokens.map((t) => [t.address, t]));
  await mergeTokenBalances(accessToken, tokenMap, v3Balances, userAddress);
  if (config.tokenRouter) {
    await mergeRoutePairables(accessToken, tokenMap, normalizeAddress(tokenAddress), userAddress);
  }
  return [...tokenMap.values()];
};

/** Route hubs a pair can go through: configured, deduplicated, neither of the traded tokens */
const routeHubsFor = (...tokens: string[]): string[] =>
  [...new Set(config.tradeRouteHubs)].filter((hub) => !tokens.includes(hub));

/**
 * Tokens reachable through a route hub the token trades with directly (multi-hop
 * via the TokenRouter): each such hub's own pairables join the list. Direct
 * entries win; the token itself is never listed.
 */
const mergeRoutePairables = async (
  accessToken: string,
  tokenMap: Map<string, SwapToken>,
  tokenAddress: string,
  userAddress: string
): Promise<void> => {
  const hubs = routeHubsFor(tokenAddress).filter((hub) => tokenMap.has(hub));
  const reachable = await Promise.all(
    hubs.map(async (hub) => {
      try {
        const [hubTokens, hubV3Balances] = await Promise.all([
          getSwapableTokenPairs(accessToken, hub, userAddress),
          getV3FundedTokenBalances(accessToken, hub),
        ]);
        const hubMap = new Map(hubTokens.map((t) => [t.address, t]));
        await mergeTokenBalances(accessToken, hubMap, hubV3Balances, userAddress);
        return [...hubMap.values()];
      } catch (err) {
        // a failed hub lookup only loses its routed tokens, never the direct list
        console.error(`Trade route pairables via ${hub} failed:`, err);
        return [];
      }
    })
  );
  for (const token of reachable.flat()) {
    if (token.address !== tokenAddress && !tokenMap.has(token.address)) tokenMap.set(token.address, token);
  }
};

// ============================================================================
// CANDIDATE DISCOVERY (composition + normalization to TradePool)
// ============================================================================

interface TradeCandidate {
  pool: TradePool;
  /** oriented reserves for direct v2 quoting */
  v2?: { reserveIn: bigint; reserveOut: bigint; feeBps: bigint };
  /** v3 orientation for the requested pair */
  v3ZeroForOne?: boolean;
  /** route hops in order, each a direct candidate (poolType "route" only) */
  legs?: TradeCandidate[];
  /** every coin of a multi-token stable pool (it can hold more than the pair) */
  coins?: string[];
}

const toWadRate = (decimalString: string | undefined): bigint => {
  const value = parseFloat(decimalString || "0");
  if (!Number.isFinite(value) || value <= 0) return 0n;
  return BigInt(Math.round(value * 1e18));
};

const oracleRateWadFor = (priceIn: bigint, priceOut: bigint): string | undefined =>
  priceIn > 0n && priceOut > 0n ? ((priceIn * WAD) / priceOut).toString() : undefined;

/** USD value (plain number) of wei-scaled balances priced by wei-scaled oracle prices */
const usdValue = (entries: { balance: bigint; price: bigint }[]): number =>
  entries.reduce((sum, { balance, price }) => sum + Number((balance * price) / WAD) / 1e18, 0);

const buildSide = (
  address: string,
  meta: RawToken | undefined,
  fallback: { name?: string; symbol?: string; decimals?: number } | undefined,
  poolBalance: string
): TradePoolSide => ({
  address,
  symbol: meta?._symbol ?? fallback?.symbol ?? "",
  name: meta?._name ?? fallback?.name ?? "",
  decimals: meta?.customDecimals ?? fallback?.decimals ?? 18,
  poolBalance,
});

const pairCandidateToTrade = (
  row: PairPoolCandidate,
  a: string,
  metaIn: RawToken | undefined,
  metaOut: RawToken | undefined,
  priceIn: bigint,
  priceOut: bigint,
  oracleRateWad: string | undefined
): TradeCandidate => {
  const inIsA = row.tokenA.address === a;
  const reserveIn = BigInt(inIsA ? row.tokenABalance : row.tokenBBalance);
  const reserveOut = BigInt(inIsA ? row.tokenBBalance : row.tokenABalance);

  const totalLiquidityUSD = usdValue([
    { balance: BigInt(row.tokenABalance), price: inIsA ? priceIn : priceOut },
    { balance: BigInt(row.tokenBBalance), price: inIsA ? priceOut : priceIn },
  ]);

  // stable pools store their live spot ratio on-chain; V2 spot is the reserve ratio
  const storedRatioWad = toWadRate(inIsA ? row.aToBRatio : row.bToARatio);
  const spotRateWad = row.isStable
    ? (storedRatioWad > 0n ? storedRatioWad : BigInt(oracleRateWad ?? "0"))
    : (reserveOut * WAD) / reserveIn;

  return {
    pool: {
      address: row.address,
      poolType: row.isStable ? "stable" : "v2",
      poolLabel: row.isStable ? "Stable" : "V2",
      feeBps: row.feeBps,
      tokenIn: buildSide(a, metaIn, undefined, reserveIn.toString()),
      tokenOut: buildSide(inIsA ? row.tokenB.address : row.tokenA.address, metaOut, undefined, reserveOut.toString()),
      spotRateWad: spotRateWad.toString(),
      oracleRateWad,
      totalLiquidityUSD,
      isPaused: row.isPaused,
      isDisabled: row.isDisabled,
    },
    v2: row.isStable ? undefined : { reserveIn, reserveOut, feeBps: BigInt(row.feeBps) },
    ...(row.coins ? { coins: row.coins } : {}),
  };
};

/**
 * All pools that can trade tokenIn -> tokenOut directly, across the three pool
 * types, normalized and oriented to the requested direction.
 */
const findDirectCandidates = async (
  accessToken: string,
  tokenIn: string,
  tokenOut: string
): Promise<TradeCandidate[]> => {
  const a = normalizeAddress(tokenIn);
  const b = normalizeAddress(tokenOut);
  if (a === b) throw new Error("Cannot trade a token with itself");

  const [v2StableCandidates, v3Pools, tokenMeta, priceMap] = await Promise.all([
    getPairPoolCandidates(accessToken, a, b),
    getV3PoolsByPair(accessToken, a, b),
    fetchTokenMetadata(accessToken, [a, b]),
    getOraclePrices(accessToken, { select: "asset:key,price:value::text", key: `in.(${a},${b})` }),
  ]);

  const priceIn = BigInt(priceMap.get(a) || "0");
  const priceOut = BigInt(priceMap.get(b) || "0");
  const oracleRateWad = oracleRateWadFor(priceIn, priceOut);
  const metaIn = tokenMeta.get(a);
  const metaOut = tokenMeta.get(b);

  const candidates: TradeCandidate[] = v2StableCandidates.pools.map((row) =>
    pairCandidateToTrade(row, a, metaIn, metaOut, priceIn, priceOut, oracleRateWad)
  );

  // --- multi-token stable pools ---
  const multis = v2StableCandidates.multiTokenPools;
  if (multis.length > 0) {
    // TVL spans every coin in the pool, not just the traded pair
    const extraCoins = [
      ...new Set(multis.flatMap((pool) => pool.coins.map((c) => c.tokenAddress.toLowerCase()))),
    ].filter((addr) => addr !== a && addr !== b);
    const extraPrices = extraCoins.length > 0
      ? await getOraclePrices(accessToken, {
          select: "asset:key,price:value::text",
          key: `in.(${extraCoins.join(",")})`,
        })
      : new Map<string, string>();
    const priceOf = (addr: string): bigint =>
      addr === a ? priceIn : addr === b ? priceOut : BigInt(extraPrices.get(addr) || "0");

    for (const pool of multis) {
      const totalLiquidityUSD = usdValue(
        pool.coins.map((c) => {
          const addr = c.tokenAddress.toLowerCase();
          return {
            balance: BigInt(pool.tokenBalances.get(addr) || pool.tokenBalances.get(c.tokenAddress) || "0"),
            price: priceOf(addr),
          };
        })
      );

      candidates.push({
        pool: {
          address: pool.address,
          poolType: "stable",
          poolLabel: "Stable",
          feeBps: pool.feeBps,
          tokenIn: buildSide(a, metaIn, undefined, pool.tokenBalances.get(a) || "0"),
          tokenOut: buildSide(b, metaOut, undefined, pool.tokenBalances.get(b) || "0"),
          // pre-quote display estimate; exact spot arrives with the quote
          spotRateWad: oracleRateWad ?? "0",
          oracleRateWad,
          totalLiquidityUSD,
          isPaused: pool.isPaused,
          isDisabled: pool.isDisabled,
        },
        coins: pool.coins.map((c) => c.tokenAddress.toLowerCase()),
      });
    }
  }

  // --- V3 pools (one per fee tier; getPoolsByPair already excludes disabled and hidden) ---
  for (const pool of v3Pools) {
    const zeroForOne = pool.token0.address === a;
    const priceWad = BigInt(pool.priceWad || "0");
    const oracleWad = BigInt(pool.oraclePriceWad || "0");
    const orient = (wad: bigint): bigint =>
      wad === 0n ? 0n : zeroForOne ? wad : (WAD * WAD) / wad;

    candidates.push({
      pool: {
        address: pool.address,
        poolType: "v3",
        poolLabel: `V3 ${pool.fee / 10000}%`,
        feeBps: pool.fee / 100,
        tokenIn: buildSide(a, metaIn, zeroForOne ? pool.token0 : pool.token1, zeroForOne ? pool.token0Balance : pool.token1Balance),
        tokenOut: buildSide(b, metaOut, zeroForOne ? pool.token1 : pool.token0, zeroForOne ? pool.token1Balance : pool.token0Balance),
        spotRateWad: orient(priceWad).toString(),
        oracleRateWad: oracleWad > 0n ? orient(oracleWad).toString() : oracleRateWad,
        totalLiquidityUSD: pool.totalLiquidityUSD,
        isPaused: pool.isPaused,
        isDisabled: pool.isDisabled,
      },
      v3ZeroForOne: zeroForOne,
    });
  }

  return candidates;
};

const isActive = ({ pool }: TradeCandidate): boolean => !pool.isPaused && !pool.isDisabled;

/** the route id for a sequence of hop pools: "route:<pool1>:<pool2>" */
const routeId = (poolAddresses: string[]): string =>
  TRADE_ROUTE_ID_PREFIX + poolAddresses.map(normalizeAddress).join(":");

const toRouteLeg = ({ pool }: TradeCandidate): TradeRouteLeg => ({
  poolAddress: pool.address,
  poolType: pool.poolType as TradeRouteLeg["poolType"],
  poolLabel: pool.poolLabel,
  tokenIn: pool.tokenIn,
  tokenOut: pool.tokenOut,
  feeBps: pool.feeBps,
});

/** product of 1e18 rates; 0 when any rate is missing */
const multiplyRates = (rates: (string | undefined)[]): bigint =>
  rates.reduce((product, rate) => (product * BigInt(rate || "0")) / WAD, WAD);

/**
 * A route candidate over direct candidates that chain (each hop's tokenOut is the
 * next hop's tokenIn). Its sides are the first hop's input and the last hop's
 * output (so the To-side liquidity cap applies to the hop that delivers), its fee
 * sums the hops, its rates multiply them, and its TVL is the shallowest hop's.
 */
const routeCandidate = (legs: TradeCandidate[]): TradeCandidate => {
  const pools = legs.map((leg) => leg.pool);
  const oracleRateWad = multiplyRates(pools.map((pool) => pool.oracleRateWad));
  return {
    pool: {
      address: routeId(pools.map((pool) => pool.address)),
      poolType: "route",
      poolLabel: `Via ${pools.slice(1).map((pool) => pool.tokenIn.symbol).join(", ")}`,
      feeBps: pools.reduce((sum, pool) => sum + pool.feeBps, 0),
      tokenIn: pools[0].tokenIn,
      tokenOut: pools[pools.length - 1].tokenOut,
      spotRateWad: multiplyRates(pools.map((pool) => pool.spotRateWad)).toString(),
      oracleRateWad: oracleRateWad > 0n ? oracleRateWad.toString() : undefined,
      totalLiquidityUSD: Math.min(...pools.map((pool) => pool.totalLiquidityUSD)),
      isPaused: pools.some((pool) => pool.isPaused),
      isDisabled: pools.some((pool) => pool.isDisabled),
      route: legs.map(toRouteLeg),
    },
    legs,
  };
};

/**
 * The hub a two-hop route through these pools trades via: the first configured
 * hub both pools hold. A route id names only its pools, so execution resolves the
 * hub with this same rule, and discovery keeps a route only where it agrees.
 */
const routeHub = (tokenIn: string, tokenOut: string, firstTokens: string[], secondTokens: string[]): string | undefined =>
  firstTokens.includes(tokenIn) && secondTokens.includes(tokenOut)
    ? routeHubsFor(tokenIn, tokenOut).find((hub) => firstTokens.includes(hub) && secondTokens.includes(hub))
    : undefined;

/** the tokens a direct candidate's pool holds */
const candidateTokens = ({ pool, coins }: TradeCandidate): string[] =>
  coins ?? [pool.tokenIn.address, pool.tokenOut.address];

/**
 * Two-hop routes tokenIn -> hub -> tokenOut, at most one per configured hub: each
 * hop uses its deepest active pool the router accepts (V3 pools are factory-scoped
 * already; V2 and stable pools must be in PoolFactory.allPools), and the second hop
 * never reuses the first hop's pool (a multi-token stable pool holding all three
 * tokens already trades the pair directly, and quoting it twice would read the
 * same balances for both hops). A hub missing a usable pool on either side yields
 * no route. A route is dropped when its pools resolve to an earlier hub, so every
 * route id appears once and executes through the hub it was quoted through.
 */
const findRouteCandidates = async (accessToken: string, a: string, b: string): Promise<TradeCandidate[]> => {
  const hubs = routeHubsFor(a, b);
  if (hubs.length === 0) return [];
  const factoryPools = fetchFactoryPools(accessToken);

  const routes = await Promise.all(
    hubs.map(async (hub) => {
      try {
        const [firstHops, secondHops, registered] = await Promise.all([
          findDirectCandidates(accessToken, a, hub),
          findDirectCandidates(accessToken, hub, b),
          factoryPools,
        ]);
        const deepestUsable = (candidates: TradeCandidate[], exclude?: string): TradeCandidate | undefined =>
          candidates
            .filter((c) => isActive(c) && c.pool.address !== exclude)
            .filter((c) => c.pool.poolType === "v3" || registered.has(c.pool.address))
            .reduce<TradeCandidate | undefined>(
              (deepest, c) => (!deepest || c.pool.totalLiquidityUSD > deepest.pool.totalLiquidityUSD ? c : deepest),
              undefined
            );
        const first = deepestUsable(firstHops);
        const second = first && deepestUsable(secondHops, first.pool.address);
        if (!first || !second) return null;
        return routeHub(a, b, candidateTokens(first), candidateTokens(second)) === hub
          ? routeCandidate([first, second])
          : null;
      } catch (err) {
        // a failed hub lookup only loses its route, never the direct pools
        console.error(`Trade route discovery via ${hub} failed:`, err);
        return null;
      }
    })
  );
  return routes.filter((route): route is TradeCandidate => route !== null);
};

/**
 * Every candidate for tokenIn -> tokenOut: the direct pools of all three types,
 * plus two-hop routes through the configured hubs when a TokenRouter is set.
 */
export const findCandidatePools = async (
  accessToken: string,
  tokenIn: string,
  tokenOut: string
): Promise<TradeCandidate[]> => {
  const a = normalizeAddress(tokenIn);
  const b = normalizeAddress(tokenOut);
  if (a === b) throw new Error("Cannot trade a token with itself");

  const [direct, routes] = await Promise.all([
    findDirectCandidates(accessToken, a, b),
    config.tokenRouter ? findRouteCandidates(accessToken, a, b) : [],
  ]);
  return [...direct, ...routes];
};

export const getTradePools = async (
  accessToken: string,
  tokenIn: string,
  tokenOut: string
): Promise<TradePool[]> => {
  const candidates = await findCandidatePools(accessToken, tokenIn, tokenOut);
  return candidates.map((c) => c.pool);
};

// ============================================================================
// QUOTES
// ============================================================================

const errorQuote = (candidate: TradeCandidate, exactOut: boolean, message: string): TradeQuote => ({
  poolAddress: candidate.pool.address,
  poolType: candidate.pool.poolType,
  poolLabel: candidate.pool.poolLabel,
  tokenIn: candidate.pool.tokenIn.address,
  tokenOut: candidate.pool.tokenOut.address,
  exactOut,
  amountIn: "0",
  amountOut: "0",
  feeAmount: "0",
  feeBps: candidate.pool.feeBps,
  priceImpact: 0,
  poolTvlUsd: candidate.pool.totalLiquidityUSD,
  error: message,
  ...(candidate.pool.route ? { route: candidate.pool.route } : {}),
});

const priceImpactPercent = (execWad: bigint, spotWad: bigint): number => {
  if (spotWad <= 0n) return 0;
  const exec = Number(execWad) / 1e18;
  const spot = Number(spotWad) / 1e18;
  return Math.abs((exec - spot) / spot) * 100;
};

/** exact quote on one direct pool, with that pool type's own math */
const quoteLeg = async (
  accessToken: string,
  candidate: TradeCandidate,
  tokenIn: string,
  tokenOut: string,
  amount: bigint,
  exactOut: boolean
): Promise<TradeQuote> => {
  const { pool } = candidate;
  const base = {
    poolAddress: pool.address,
    poolType: pool.poolType,
    poolLabel: pool.poolLabel,
    tokenIn: pool.tokenIn.address,
    tokenOut: pool.tokenOut.address,
    exactOut,
    poolTvlUsd: pool.totalLiquidityUSD,
  };

  if (pool.poolType === "v2") {
    if (pool.isPaused) throw new Error("Pool is paused");
    const { reserveIn, reserveOut, feeBps } = candidate.v2!;
    const result = exactOut
      ? getV2QuoteExactOut(amount, reserveIn, reserveOut, feeBps)
      : getV2QuoteExactIn(amount, reserveIn, reserveOut, feeBps);
    if (result.amountOut <= 0n) throw new Error("Pool has insufficient liquidity for this trade");
    const spotWad = (reserveOut * WAD) / reserveIn;
    const execWad = (result.amountOut * WAD) / result.amountIn;
    return {
      ...base,
      amountIn: result.amountIn.toString(),
      amountOut: result.amountOut.toString(),
      feeAmount: result.feeAmount.toString(),
      feeBps: Number(feeBps),
      priceImpact: priceImpactPercent(execWad, spotWad),
      spotRateWad: spotWad.toString(),
    };
  }

  if (pool.poolType === "stable") {
    const quote = await getStableQuote(
      accessToken,
      pool.address,
      tokenIn,
      tokenOut,
      exactOut ? -amount : amount
    );
    return {
      ...base,
      amountIn: quote.amountIn,
      amountOut: quote.amountOut,
      feeAmount: quote.feeAmount,
      feeBps: quote.fee,
      priceImpact: quote.priceImpact,
      spotRateWad: quote.spotRateWad,
    };
  }

  // v3
  const quote = await getV3Quote(
    accessToken,
    pool.address,
    candidate.v3ZeroForOne!,
    exactOut ? -amount : amount
  );
  if (BigInt(quote.amountOut) <= 0n) throw new Error("Pool has insufficient liquidity for this trade");
  return {
    ...base,
    amountIn: quote.amountIn,
    amountOut: quote.amountOut,
    feeAmount: quote.feeAmount,
    feeBps: quote.fee / 100,
    priceImpact: quote.priceImpact,
    spotRateWad: pool.spotRateWad,
    partialFill: quote.partialFill,
  };
};

/**
 * Quotes a route's hops in sequence, each with its pool's own math, returned in hop
 * order. A hop can only trade what its neighbour produces: exact input runs
 * forwards (each hop's output feeds the next), exact output backwards (each hop
 * must deliver the next hop's input). Any hop failing, or filling partially,
 * fails the route — the router executes all hops or none.
 */
const quoteHops = async (
  accessToken: string,
  legs: TradeCandidate[],
  amount: bigint,
  exactOut: boolean
): Promise<TradeQuote[]> => {
  const hopQuotes: TradeQuote[] = [];
  let hopAmount = amount;
  for (const leg of exactOut ? [...legs].reverse() : legs) {
    const quote = await quoteLeg(
      accessToken,
      leg,
      leg.pool.tokenIn.address,
      leg.pool.tokenOut.address,
      hopAmount,
      exactOut
    );
    if (quote.partialFill || BigInt(quote.amountIn) <= 0n || BigInt(quote.amountOut) <= 0n) {
      throw new Error("Pool has insufficient liquidity for this trade");
    }
    hopQuotes.push(quote);
    hopAmount = BigInt(exactOut ? quote.amountIn : quote.amountOut);
  }
  return exactOut ? hopQuotes.reverse() : hopQuotes;
};

/**
 * Exact quote for a route. Exact output is quoted backwards for the input it needs,
 * then re-run forwards from that input, because that is how the router executes:
 * every hop as exact input of the previous hop's whole output, reverting unless the
 * pool takes all of it. Exact-output rounding can hand a later hop more than the
 * backward pass asked of it, which a pool at its liquidity limit cannot fill — the
 * forward pass catches that, and its amounts are the ones reported.
 */
const quoteRoute = async (
  accessToken: string,
  candidate: TradeCandidate,
  amount: bigint,
  exactOut: boolean
): Promise<TradeQuote> => {
  const { pool } = candidate;
  const legs = candidate.legs!;
  let hopQuotes = await quoteHops(accessToken, legs, amount, exactOut);
  if (exactOut) hopQuotes = await quoteHops(accessToken, legs, BigInt(hopQuotes[0].amountIn), false);

  const amountIn = BigInt(hopQuotes[0].amountIn);
  const amountOut = BigInt(hopQuotes[hopQuotes.length - 1].amountOut);
  const spotWad = multiplyRates(hopQuotes.map((quote, i) => quote.spotRateWad ?? legs[i].pool.spotRateWad));
  return {
    poolAddress: pool.address,
    poolType: pool.poolType,
    poolLabel: pool.poolLabel,
    tokenIn: pool.tokenIn.address,
    tokenOut: pool.tokenOut.address,
    exactOut,
    amountIn: amountIn.toString(),
    amountOut: amountOut.toString(),
    feeAmount: "0",
    feeBps: hopQuotes.reduce((sum, quote) => sum + quote.feeBps, 0),
    priceImpact: priceImpactPercent((amountOut * WAD) / amountIn, spotWad),
    spotRateWad: spotWad.toString(),
    poolTvlUsd: pool.totalLiquidityUSD,
    route: legs.map((leg, i) => ({
      ...toRouteLeg(leg),
      feeBps: hopQuotes[i].feeBps,
      amountIn: hopQuotes[i].amountIn,
      amountOut: hopQuotes[i].amountOut,
    })),
  };
};

const quoteCandidate = (
  accessToken: string,
  candidate: TradeCandidate,
  tokenIn: string,
  tokenOut: string,
  amount: bigint,
  exactOut: boolean
): Promise<TradeQuote> =>
  candidate.legs
    ? quoteRoute(accessToken, candidate, amount, exactOut)
    : quoteLeg(accessToken, candidate, tokenIn, tokenOut, amount, exactOut);

export const getTradeQuotes = async (
  accessToken: string,
  tokenIn: string,
  tokenOut: string,
  amount: bigint,
  type: "EXACT_INPUT" | "EXACT_OUTPUT"
): Promise<TradeQuoteResponse> => {
  if (amount <= 0n) throw new Error("Amount must be greater than 0");
  const exactOut = type === "EXACT_OUTPUT";

  const candidates = await findCandidatePools(accessToken, tokenIn, tokenOut);
  if (candidates.length === 0) {
    // a pair with no pools is a valid, empty answer — the UI transiently holds
    // un-pairable combos while the user switches tokens (the To token corrects
    // itself once the pairable list loads)
    return {
      tokenIn: normalizeAddress(tokenIn),
      tokenOut: normalizeAddress(tokenOut),
      amount: amount.toString(),
      type,
      quotes: [],
      bestPoolAddress: null,
    };
  }

  const quotes = await Promise.all(
    candidates.map((candidate) =>
      quoteCandidate(accessToken, candidate, tokenIn, tokenOut, amount, exactOut).catch(
        (err: Error) => errorQuote(candidate, exactOut, err.message)
      )
    )
  );

  const activeByAddress = new Map(candidates.map((c) => [c.pool.address, !c.pool.isPaused && !c.pool.isDisabled]));
  const executable = quotes.filter(
    (q) =>
      !q.error &&
      activeByAddress.get(q.poolAddress) &&
      !(exactOut && q.partialFill) &&
      BigInt(q.amountOut) > 0n &&
      BigInt(q.amountIn) > 0n
  );

  let best: TradeQuote | null = null;
  for (const quote of executable) {
    if (!best) { best = quote; continue; }
    const better = exactOut
      ? BigInt(quote.amountIn) < BigInt(best.amountIn)
      : BigInt(quote.amountOut) > BigInt(best.amountOut);
    if (better) best = quote;
  }

  return {
    tokenIn: normalizeAddress(tokenIn),
    tokenOut: normalizeAddress(tokenOut),
    amount: amount.toString(),
    type,
    quotes,
    bestPoolAddress: best?.poolAddress ?? null,
  };
};

// ============================================================================
// EXECUTION
// ============================================================================

/** A route hop's pool, identified the way executeTradeSwap identifies a pool */
type RouteLegPool =
  | { address: string; kind: "stable"; tokens: string[]; coins: { coinIndex: number; tokenAddress: string }[] }
  | { address: string; kind: "v3" | "v2"; tokens: string[] };

const fetchRouteLegPool = async (accessToken: string, address: string): Promise<RouteLegPool> => {
  const coins = await fetchPoolCoins(accessToken, address);
  if (coins.length > 0) {
    return { address, kind: "stable", tokens: coins.map((c) => normalizeAddress(c.tokenAddress)), coins };
  }
  const v3Pair = (await getV3PoolTokenPairs(accessToken, [address])).get(address);
  if (v3Pair) return { address, kind: "v3", tokens: [v3Pair.token0, v3Pair.token1].map(normalizeAddress) };
  const pool = await fetchPoolTokenAddresses(accessToken, address);
  if (pool) return { address, kind: "v2", tokens: [pool.tokenA, pool.tokenB].map(normalizeAddress) };
  throw new Error(`Pool not found: ${address}`);
};

/**
 * The router step for one hop, derived entirely from on-chain pool state: action,
 * direction (V2 isAToB / V3 zeroForOne), stable coin indices, the V3 default price
 * limit and the factory registration index. Every hop's own floor is 1 (the
 * router requires a non-zero one); the trade's protection is the route's final
 * minimum, which reverts every hop when missed.
 */
const buildRouteStep = async (
  accessToken: string,
  leg: RouteLegPool,
  tokenIn: string,
  tokenOut: string,
  factoryPools: Map<string, number>
): Promise<RouteStepData> => {
  const base = { target: leg.address, tokenIn, tokenOut, minAmountOut: "1" };
  const factoryPoolIndex = (): string => {
    const index = factoryPools.get(leg.address);
    if (index === undefined) throw new Error(`Pool ${leg.address} is not registered with the pool factory`);
    return index.toString();
  };

  if (leg.kind === "stable") {
    return {
      ...base,
      action: ROUTE_ACTION.SWAP_STABLE,
      parameter1: resolveCoinIndex(leg.coins, tokenIn).toString(),
      parameter2: resolveCoinIndex(leg.coins, tokenOut).toString(),
      direction: false,
      factoryPoolIndex: factoryPoolIndex(),
    };
  }

  if (leg.kind === "v3") {
    const step = await getV3RouteSwapStep(accessToken, leg.address, tokenIn, tokenOut);
    if (!step) throw new Error(`Pool ${leg.address} is not registered with the V3 pool factory`);
    return {
      ...base,
      action: ROUTE_ACTION.SWAP_V3,
      parameter1: step.sqrtPriceLimitX96,
      parameter2: "0",
      direction: step.zeroForOne,
      factoryPoolIndex: "0",
    };
  }

  return {
    ...base,
    action: ROUTE_ACTION.SWAP_V2,
    parameter1: "0",
    parameter2: "0",
    direction: leg.tokens[0] === tokenIn,
    factoryPoolIndex: factoryPoolIndex(),
  };
};

/** the hop pools of a route id, bare lowercase, in order; a pool may not repeat */
export const parseRouteId = (id: string): string[] => {
  const trimmed = id.trim();
  if (!TRADE_ROUTE_ID_PATTERN.test(trimmed)) throw new Error(`Invalid route: ${id}`);
  const pools = trimmed.slice(TRADE_ROUTE_ID_PREFIX.length).split(":").map(normalizeAddress);
  if (new Set(pools).size !== pools.length) throw new Error(`Invalid route: ${id}`);
  return pools;
};

/**
 * Router steps for a route id: the client names only the pools, everything else
 * is resolved here — the hub (routeHub, the rule discovery quoted with), each
 * hop's orientation and parameters. Hidden pools and pools that do not chain
 * tokenIn -> hub -> tokenOut are refused.
 */
export const buildRouteSteps = async (
  accessToken: string,
  id: string,
  tokenIn: string,
  tokenOut: string
): Promise<RouteStepData[]> => {
  const poolAddresses = parseRouteId(id);
  if (poolAddresses.some((address) => config.hiddenSwapPools.has(address))) {
    throw new Error("Pool is not available for trading");
  }
  const [first, second] = await Promise.all(poolAddresses.map((address) => fetchRouteLegPool(accessToken, address)));
  const hub = routeHub(tokenIn, tokenOut, first.tokens, second.tokens);
  if (!hub) throw new Error("Route does not connect the traded tokens through a trade hub");
  const factoryPools = first.kind === "v3" && second.kind === "v3" ? new Map() : await fetchFactoryPools(accessToken);
  return Promise.all([
    buildRouteStep(accessToken, first, tokenIn, hub, factoryPools),
    buildRouteStep(accessToken, second, hub, tokenOut, factoryPools),
  ]);
};

/**
 * A routed trade: approve the router for the input, then one
 * TokenRouter.executeRouteWithActions call that runs every hop and pays the
 * output to the user, reverting unless it reaches minAmountOut.
 */
const executeRouteSwap = async (
  accessToken: string,
  params: TradeSwapParams,
  userAddress: string
): Promise<TransactionResponse> => {
  if (!config.tokenRouter) throw new Error("Multi-hop trading is not available");
  const tokenIn = normalizeAddress(params.tokenIn);
  const tokenOut = normalizeAddress(params.tokenOut);
  if (tokenIn === tokenOut) throw new Error("Cannot trade a token with itself");

  const steps = await buildRouteSteps(accessToken, params.poolAddress, tokenIn, tokenOut);
  const tx = await buildFunctionTx([
    buildTokenApprovalTx(tokenIn, config.tokenRouter, params.amountIn),
    {
      contractName: "TokenRouter",
      contractAddress: config.tokenRouter,
      method: "executeRouteWithActions",
      args: {
        tokenIn,
        expectedTokenOut: tokenOut,
        amountIn: params.amountIn,
        recipient: userAddress,
        steps,
        deadline: Math.floor(Date.now() / 1000) + TRADE_DEADLINE_SECONDS,
        minFinalOut: params.minAmountOut,
      },
    },
  ], userAddress, accessToken);
  return executeTransaction(accessToken, tx);
};

/**
 * One execute entrypoint for all pool types: identifies which contract the
 * pool address belongs to (via the domain services) and dispatches to the
 * matching swap call. StablePool is checked before Pool because 2-coin stable
 * pools exist in both tables — they execute via exchange(i,j,...), the same
 * path their quote simulated. A route id executes through the TokenRouter.
 */
export const executeTradeSwap = async (
  accessToken: string,
  params: TradeSwapParams,
  userAddress: string
): Promise<TransactionResponse> => {
  if (params.poolAddress.trim().toLowerCase().startsWith(TRADE_ROUTE_ID_PREFIX)) {
    return executeRouteSwap(accessToken, params, userAddress);
  }
  const poolAddress = normalizeAddress(params.poolAddress);
  // hidden pools are never listed or quoted; refuse execution too so a stale
  // client (cached quote from before the pool was hidden) cannot trade on them
  if (config.hiddenSwapPools.has(poolAddress)) throw new Error("Pool is not available for trading");
  const tokenIn = normalizeAddress(params.tokenIn);
  const tokenOut = normalizeAddress(params.tokenOut);
  if (tokenIn === tokenOut) throw new Error("Cannot trade a token with itself");
  const deadline = Math.floor(Date.now() / 1000) + TRADE_DEADLINE_SECONDS;

  // stable? (checked first: 2-coin stables also have a Pool-table row)
  const stableCoins = await fetchPoolCoins(accessToken, poolAddress);
  if (stableCoins.length > 0) {
    return exchangeMultiToken(
      accessToken,
      { poolAddress, tokenIn, tokenOut, amountIn: params.amountIn, minAmountOut: params.minAmountOut, deadline },
      userAddress
    );
  }

  // v3?
  const v3Pairs = await getV3PoolTokenPairs(accessToken, [poolAddress]);
  const v3Pair = v3Pairs.get(poolAddress);
  if (v3Pair) {
    const zeroForOne = v3Pair.token0 === tokenIn;
    if (!zeroForOne && v3Pair.token1 !== tokenIn) throw new Error(`Token ${params.tokenIn} not found in pool`);
    if ((zeroForOne ? v3Pair.token1 : v3Pair.token0) !== tokenOut) throw new Error(`Token ${params.tokenOut} not found in pool`);
    return executeV3Swap(
      accessToken,
      {
        poolAddress,
        zeroForOne,
        // always executed as exact input; the slippage floor maps to amountLimit
        amountSpecified: params.amountIn,
        amountLimit: params.minAmountOut,
      },
      userAddress
    );
  }

  // v2?
  const pool = await fetchPoolTokenAddresses(accessToken, poolAddress);
  if (!pool) throw new Error(`Pool not found: ${params.poolAddress}`);
  const isAToB = pool.tokenA === tokenIn;
  if (!isAToB && pool.tokenB !== tokenIn) throw new Error(`Token ${params.tokenIn} not found in pool`);
  if ((isAToB ? pool.tokenB : pool.tokenA) !== tokenOut) throw new Error(`Token ${params.tokenOut} not found in pool`);
  return executeV2Swap(
    accessToken,
    { poolAddress, isAToB, amountIn: params.amountIn, minAmountOut: params.minAmountOut, deadline },
    userAddress
  );
};
