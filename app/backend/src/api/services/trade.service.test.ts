import assert from "node:assert/strict";
import test from "node:test";
import * as config from "../../config/config";
import * as swappingService from "./swapping.service";
import * as poolV3Service from "./poolV3.service";
import * as oracleService from "./oracle.service";
import * as swappingHelper from "../helpers/swapping.helper";
import * as txBuilder from "../../utils/txBuilder";
import * as txHelper from "../../utils/txHelper";
import { getV2QuoteExactIn, getV2QuoteExactOut } from "../helpers/poolV2Math.helper";
import {
  buildRouteSteps,
  executeTradeSwap,
  getTradePairableTokens,
  getTradePools,
  getTradeQuotes,
  parseRouteId,
} from "./trade.service";

const WAD = 10n ** 18n;
const IN = "1".repeat(40);
const OUT = "2".repeat(40);
const HUB = "937efa7e3a77e20bbdbd7c0d32b6514f368c1010"; // USDST, the default hub
const ROUTER = "9".repeat(40);
const USER = "8".repeat(40);
const IN_HUB_POOL = "a".repeat(40);
const HUB_OUT_POOL = "b".repeat(40);
const DIRECT_POOL = "c".repeat(40);
const ROUTE_ID = `route:${IN_HUB_POOL}:${HUB_OUT_POOL}`;
const HUB2 = "3".repeat(40);
const OTHER = "4".repeat(40);
const MULTI_P = "d".repeat(40);
const MULTI_Q = "e".repeat(40);
const SYMBOLS: Record<string, string> = { [IN]: "TKIN", [OUT]: "TKOUT", [HUB]: "USDST", [HUB2]: "HUB2", [OTHER]: "OTHER" };

interface V2Pool {
  address: string;
  tokenA: string;
  tokenB: string;
  reserveA: bigint;
  reserveB: bigint;
  isPaused?: boolean;
}

const pairToken = (address: string) => ({
  address,
  _name: SYMBOLS[address],
  _symbol: SYMBOLS[address],
  customDecimals: 18,
  status: "2",
});

const pairCandidate = (pool: V2Pool): swappingService.PairPoolCandidate => ({
  address: pool.address,
  isStable: false,
  isPaused: pool.isPaused ?? false,
  isDisabled: false,
  feeBps: 30,
  tokenA: pairToken(pool.tokenA),
  tokenB: pairToken(pool.tokenB),
  tokenABalance: pool.reserveA.toString(),
  tokenBBalance: pool.reserveB.toString(),
  aToBRatio: "0",
  bToARatio: "0",
});

/** a multi-token stable pool: its coins are the keys of `balances` */
interface MultiPool {
  address: string;
  balances: Record<string, bigint>;
}

const multiCandidate = (pool: MultiPool): swappingService.MultiTokenPoolCandidate => ({
  address: pool.address,
  lpToken: "",
  fee: "0",
  coins: Object.keys(pool.balances).map((tokenAddress, coinIndex) => ({ coinIndex, tokenAddress })),
  tokenBalances: new Map(Object.entries(pool.balances).map(([token, balance]) => [token, balance.toString()])),
  isPaused: false,
  isDisabled: false,
  feeBps: 4,
});

const withConfig = (t: any, values: Partial<Record<"tokenRouter", string>> & { tradeRouteHubs?: string[] }) => {
  const previous = { tokenRouter: config.tokenRouter, tradeRouteHubs: config.tradeRouteHubs };
  Object.assign(config as any, values);
  t.after(() => Object.assign(config as any, previous));
};

/**
 * Pool universe of V2 and multi-token stable pools: discovery, metadata, prices and
 * the PoolFactory record answer from it. Every pool is registered unless listed.
 */
const mockV2Pools = (
  t: any,
  pools: V2Pool[],
  { multis = [], unregistered = [] }: { multis?: MultiPool[]; unregistered?: string[] } = {}
): string[][] => {
  const pairQueries: string[][] = [];
  t.mock.method(swappingService, "getPairPoolCandidates", async (_token: string, a: string, b: string) => {
    pairQueries.push([a, b]);
    return {
      pools: pools
        .filter((p) => new Set([p.tokenA, p.tokenB, a, b]).size === 2)
        .map(pairCandidate),
      multiTokenPools: multis.filter((p) => a in p.balances && b in p.balances).map(multiCandidate),
    };
  });
  t.mock.method(swappingHelper, "fetchFactoryPools", async () =>
    new Map(
      [...pools.map((p) => p.address), ...multis.map((p) => p.address)]
        .filter((address) => !unregistered.includes(address))
        .map((address, index) => [address, index])
    )
  );
  t.mock.method(poolV3Service, "getPoolsByPair", async () => []);
  t.mock.method(swappingHelper, "fetchTokenMetadata", async (_token: string, addresses: string[]) =>
    new Map(addresses.map((address) => [address, { ...pairToken(address), _totalSupply: "0", balances: [], images: [] }]))
  );
  t.mock.method(oracleService, "getOraclePrices", async (_token: string, params: { key: string }) => {
    const addresses = params.key.replace(/^in\.\(|\)$/g, "").split(",");
    return new Map(addresses.map((address) => [address, WAD.toString()]));
  });
  return pairQueries;
};

const inHub: V2Pool = { address: IN_HUB_POOL, tokenA: IN, tokenB: HUB, reserveA: 1000n * WAD, reserveB: 2000n * WAD };
const hubOut: V2Pool = { address: HUB_OUT_POOL, tokenA: OUT, tokenB: HUB, reserveA: 500n * WAD, reserveB: 4000n * WAD };

test("a pair with no direct pool is quoted through the hub, hop outputs feeding the next hop", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockV2Pools(t, [inHub, hubOut]);
  const amount = 10n * WAD;

  const response = await getTradeQuotes("token", IN, OUT, amount, "EXACT_INPUT");

  const first = getV2QuoteExactIn(amount, inHub.reserveA, inHub.reserveB, 30n);
  const second = getV2QuoteExactIn(first.amountOut, hubOut.reserveB, hubOut.reserveA, 30n);
  assert.equal(response.quotes.length, 1);
  const [quote] = response.quotes;
  assert.equal(quote.poolAddress, ROUTE_ID);
  assert.equal(quote.poolType, "route");
  assert.equal(quote.poolLabel, "Via USDST");
  assert.equal(quote.amountIn, amount.toString());
  assert.equal(quote.amountOut, second.amountOut.toString());
  assert.equal(quote.feeAmount, "0");
  assert.equal(quote.feeBps, 60);
  assert.deepEqual(
    quote.route!.map((leg) => [leg.poolAddress, leg.tokenIn.address, leg.tokenOut.address, leg.amountIn, leg.amountOut]),
    [
      [IN_HUB_POOL, IN, HUB, amount.toString(), first.amountOut.toString()],
      [HUB_OUT_POOL, HUB, OUT, first.amountOut.toString(), second.amountOut.toString()],
    ]
  );
  // spot is the product of the hop spots: 2 USDST per TKIN, then 1/8 TKOUT per USDST
  assert.equal(quote.spotRateWad, (WAD / 4n).toString());
  assert.equal(response.bestPoolAddress, ROUTE_ID);
});

test("a route pool takes its sides from the first and last hop, its TVL from the shallowest", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockV2Pools(t, [inHub, hubOut]);

  const [pool] = await getTradePools("token", IN, OUT);

  assert.equal(pool.address, ROUTE_ID);
  assert.equal(pool.tokenIn.address, IN);
  assert.equal(pool.tokenIn.poolBalance, inHub.reserveA.toString());
  assert.equal(pool.tokenOut.address, OUT);
  assert.equal(pool.tokenOut.poolBalance, hubOut.reserveA.toString());
  assert.equal(pool.totalLiquidityUSD, 3000);
  assert.equal(pool.oracleRateWad, WAD.toString());
  assert.equal(pool.isPaused, false);
  assert.deepEqual(pool.route!.map((leg) => leg.poolLabel), ["V2", "V2"]);
});

test("exact output quotes the hops backwards: the first hop must deliver the second hop's input", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockV2Pools(t, [inHub, hubOut]);
  const amount = 5n * WAD;

  const response = await getTradeQuotes("token", IN, OUT, amount, "EXACT_OUTPUT");

  const second = getV2QuoteExactOut(amount, hubOut.reserveB, hubOut.reserveA, 30n);
  const first = getV2QuoteExactOut(second.amountIn, inHub.reserveA, inHub.reserveB, 30n);
  const [quote] = response.quotes;
  assert.equal(quote.exactOut, true);
  assert.equal(quote.amountIn, first.amountIn.toString());
  assert.equal(quote.amountOut, amount.toString());
  assert.equal(quote.route![0].amountOut, second.amountIn.toString());
  assert.equal(response.bestPoolAddress, ROUTE_ID);
});

test("a route is best only when it beats the direct pool", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  const amount = 10n * WAD;
  const first = getV2QuoteExactIn(amount, inHub.reserveA, inHub.reserveB, 30n);
  const routed = getV2QuoteExactIn(first.amountOut, hubOut.reserveB, hubOut.reserveA, 30n).amountOut;

  await t.test("shallow direct pool: the route wins", async (st) => {
    mockV2Pools(st, [inHub, hubOut, { address: DIRECT_POOL, tokenA: IN, tokenB: OUT, reserveA: 100n * WAD, reserveB: 25n * WAD }]);
    const response = await getTradeQuotes("token", IN, OUT, amount, "EXACT_INPUT");
    assert.deepEqual(response.quotes.map((q) => q.poolAddress), [DIRECT_POOL, ROUTE_ID]);
    assert.ok(BigInt(response.quotes[0].amountOut) < routed);
    assert.equal(response.bestPoolAddress, ROUTE_ID);
  });

  await t.test("deep direct pool: the direct pool wins, on output and on input", async (st) => {
    mockV2Pools(st, [inHub, hubOut, { address: DIRECT_POOL, tokenA: IN, tokenB: OUT, reserveA: 100_000n * WAD, reserveB: 30_000n * WAD }]);
    const exactIn = await getTradeQuotes("token", IN, OUT, amount, "EXACT_INPUT");
    assert.ok(BigInt(exactIn.quotes[0].amountOut) > routed);
    assert.equal(exactIn.bestPoolAddress, DIRECT_POOL);
    const exactOut = await getTradeQuotes("token", IN, OUT, WAD, "EXACT_OUTPUT");
    assert.ok(BigInt(exactOut.quotes[0].amountIn) < BigInt(exactOut.quotes[1].amountIn));
    assert.equal(exactOut.bestPoolAddress, DIRECT_POOL);
  });
});

test("a hub with a paused pool on either side yields no route", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockV2Pools(t, [inHub, { ...hubOut, isPaused: true }]);
  const response = await getTradeQuotes("token", IN, OUT, WAD, "EXACT_INPUT");
  assert.deepEqual(response.quotes, []);
  assert.equal(response.bestPoolAddress, null);
});

test("a failing hop fails the route quote and keeps it out of best-pool selection", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockV2Pools(t, [inHub, hubOut]);
  // more output than the last hop holds
  const response = await getTradeQuotes("token", IN, OUT, hubOut.reserveA, "EXACT_OUTPUT");
  assert.equal(response.quotes.length, 1);
  assert.match(response.quotes[0].error!, /exceeds pool reserves/);
  assert.equal(response.quotes[0].route!.length, 2);
  assert.equal(response.bestPoolAddress, null);
});

test("two hubs that both pools hold give one route, through the first hub, which execution resolves too", async (t) => {
  withConfig(t, { tokenRouter: ROUTER, tradeRouteHubs: [HUB, HUB2] });
  const balance = 1000n * WAD;
  mockV2Pools(t, [], {
    multis: [
      { address: MULTI_P, balances: { [IN]: balance, [HUB]: balance, [HUB2]: balance } },
      { address: MULTI_Q, balances: { [HUB]: balance, [HUB2]: balance, [OUT]: balance } },
    ],
  });

  const pools = await getTradePools("token", IN, OUT);

  assert.deepEqual(pools.map((pool) => pool.address), [`route:${MULTI_P}:${MULTI_Q}`]);
  assert.equal(pools[0].poolLabel, "Via USDST");
  assert.deepEqual(pools[0].route!.map((leg) => [leg.tokenIn.address, leg.tokenOut.address]), [[IN, HUB], [HUB, OUT]]);

  t.mock.method(swappingHelper, "fetchPoolCoins", async (_token: string, address: string) =>
    [IN, HUB, HUB2, OUT]
      .filter((token) => (address === MULTI_P ? token !== OUT : token !== IN))
      .map((tokenAddress, coinIndex) => ({ coinIndex, tokenAddress }))
  );
  const steps = await buildRouteSteps("token", pools[0].address, IN, OUT);
  assert.deepEqual(steps.map((step) => [step.tokenIn, step.tokenOut]), [[IN, HUB], [HUB, OUT]]);
});

test("a hop skips a deeper pool the PoolFactory never recorded for the next-deepest registered one", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  const deep = 100_000n * WAD;
  mockV2Pools(t, [inHub, hubOut], {
    multis: [{ address: MULTI_P, balances: { [IN]: deep, [HUB]: deep, [OTHER]: deep } }],
    unregistered: [MULTI_P],
  });

  const pools = await getTradePools("token", IN, OUT);

  assert.deepEqual(pools.map((pool) => pool.address), [ROUTE_ID]);
});

test("the second hop never reuses the first hop's pool", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  const deep = 100_000n * WAD;
  mockV2Pools(t, [hubOut], {
    multis: [{ address: MULTI_P, balances: { [IN]: deep, [HUB]: deep, [OUT]: deep } }],
  });

  const pools = await getTradePools("token", IN, OUT);

  // the multi-token pool trades the pair directly; the route pairs it with the next pool
  assert.deepEqual(pools.map((pool) => pool.address), [MULTI_P, `route:${MULTI_P}:${HUB_OUT_POOL}`]);
});

test("without a TokenRouter only direct pools are discovered, quoted and paired", async (t) => {
  withConfig(t, { tokenRouter: "" });
  const pairQueries = mockV2Pools(t, [inHub, hubOut]);

  const response = await getTradeQuotes("token", IN, OUT, WAD, "EXACT_INPUT");
  assert.deepEqual(response.quotes, []);
  assert.deepEqual(pairQueries, [[IN, OUT]]);

  const hubPairs = t.mock.method(swappingService, "getSwapableTokenPairs", async () => [{ address: HUB }]);
  t.mock.method(poolV3Service, "getFundedPoolTokenBalances", async () => new Map());
  const pairables = await getTradePairableTokens("token", IN, USER);
  assert.deepEqual(pairables.map((token) => token.address), [HUB]);
  assert.equal(hubPairs.mock.callCount(), 1);
});

test("pairable tokens include those reachable through a hub the token trades with", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  const direct: Record<string, string[]> = { [IN]: [HUB], [HUB]: [IN, OUT] };
  t.mock.method(swappingService, "getSwapableTokenPairs", async (_token: string, address: string) =>
    (direct[address] ?? []).map((pair) => ({ address: pair }))
  );
  t.mock.method(poolV3Service, "getFundedPoolTokenBalances", async () => new Map());

  const pairables = await getTradePairableTokens("token", IN, USER);

  assert.deepEqual(pairables.map((token) => token.address), [HUB, OUT]);
});

test("route ids parse to their two hop pools, bare and lowercase", () => {
  assert.deepEqual(parseRouteId(`route:0x${"A".repeat(40)}:${HUB_OUT_POOL}`), [IN_HUB_POOL, HUB_OUT_POOL]);
  assert.throws(() => parseRouteId(`route:${IN_HUB_POOL}`), /Invalid route/);
  assert.throws(() => parseRouteId(`route:${IN_HUB_POOL}:${HUB_OUT_POOL}:${DIRECT_POOL}`), /Invalid route/);
  assert.throws(() => parseRouteId(IN_HUB_POOL), /Invalid route/);
  assert.throws(() => parseRouteId(`route:${IN_HUB_POOL}:0x${"A".repeat(40)}`), /Invalid route/);
});

/** stable IN/HUB first hop (coins HUB=0, IN=1), V3 HUB/OUT second hop (token0 = OUT), V2 pools elsewhere */
const mockRoutePools = (t: any, overrides: { v2?: Record<string, { tokenA: string; tokenB: string }> } = {}) => {
  t.mock.method(swappingHelper, "fetchPoolCoins", async (_token: string, address: string) =>
    address === IN_HUB_POOL ? [{ coinIndex: 0, tokenAddress: HUB }, { coinIndex: 1, tokenAddress: IN }] : []
  );
  t.mock.method(poolV3Service, "getPoolTokenPairs", async (_token: string, addresses: string[]) =>
    new Map(addresses.filter((a) => a === HUB_OUT_POOL).map((a) => [a, { token0: OUT, token1: HUB }]))
  );
  const v3Steps = t.mock.method(poolV3Service, "getRouteSwapStep", async (_token: string, address: string, tokenIn: string) =>
    address === HUB_OUT_POOL ? { zeroForOne: tokenIn === OUT, sqrtPriceLimitX96: "4295128740" } : null
  );
  t.mock.method(swappingHelper, "fetchPoolTokenAddresses", async (_token: string, address: string) => overrides.v2?.[address]);
  t.mock.method(swappingHelper, "fetchFactoryPools", async () => new Map([[IN_HUB_POOL, 7], [DIRECT_POOL, 3]]));
  return v3Steps;
};

test("a routed swap is approve + executeRouteWithActions with server-derived steps", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  const v3Steps = mockRoutePools(t);
  let built: any[] = [];
  t.mock.method(txBuilder, "buildFunctionTx", async (inputs: any[], user: string) => {
    built = inputs;
    assert.equal(user, USER);
    return { txs: inputs, txParams: {} };
  });
  t.mock.method(txHelper, "executeTransaction", async () => ({ status: "Success", hash: "ab" }));

  const before = Math.floor(Date.now() / 1000);
  const result = await executeTradeSwap(
    "token",
    { poolAddress: ROUTE_ID, tokenIn: `0x${IN}`, tokenOut: OUT, amountIn: "1000", minAmountOut: "950" },
    USER
  );

  assert.deepEqual(result, { status: "Success", hash: "ab" });
  assert.equal(built.length, 2);
  assert.deepEqual(built[0], {
    contractName: "Token",
    contractAddress: IN,
    method: "approve",
    args: { spender: ROUTER, value: "1000" },
  });
  const { args, ...call } = built[1];
  assert.deepEqual(call, { contractName: "TokenRouter", contractAddress: ROUTER, method: "executeRouteWithActions" });
  const { deadline, ...rest } = args;
  assert.ok(deadline >= before + 300 && deadline <= Math.floor(Date.now() / 1000) + 300);
  assert.deepEqual(rest, {
    tokenIn: IN,
    expectedTokenOut: OUT,
    amountIn: "1000",
    recipient: USER,
    minFinalOut: "950",
    steps: [
      {
        action: 2,
        target: IN_HUB_POOL,
        tokenIn: IN,
        tokenOut: HUB,
        minAmountOut: "1",
        parameter1: "1",
        parameter2: "0",
        direction: false,
        factoryPoolIndex: "7",
      },
      {
        action: 3,
        target: HUB_OUT_POOL,
        tokenIn: HUB,
        tokenOut: OUT,
        minAmountOut: "1",
        parameter1: "4295128740",
        parameter2: "0",
        direction: false,
        factoryPoolIndex: "0",
      },
    ],
  });
  assert.deepEqual(v3Steps.mock.calls[0].arguments.slice(1), [HUB_OUT_POOL, HUB, OUT]);
});

test("a V2 hop gets its isAToB direction and factory index", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockRoutePools(t, { v2: { [DIRECT_POOL]: { tokenA: HUB, tokenB: OUT } } });

  const steps = await buildRouteSteps("token", `route:${IN_HUB_POOL}:${DIRECT_POOL}`, IN, OUT);

  assert.deepEqual(
    { action: steps[1].action, direction: steps[1].direction, factoryPoolIndex: steps[1].factoryPoolIndex, minAmountOut: steps[1].minAmountOut },
    { action: 1, direction: true, factoryPoolIndex: "3", minAmountOut: "1" }
  );
});

test("routes through a hidden pool, an unregistered pool or pools that do not chain are refused", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockRoutePools(t, { v2: { [DIRECT_POOL]: { tokenA: IN, tokenB: OUT } } });
  const hidden = [...config.hiddenSwapPools][0];

  await assert.rejects(buildRouteSteps("token", `route:${IN_HUB_POOL}:${hidden}`, IN, OUT), /not available for trading/);
  // the second pool does not hold the hub
  await assert.rejects(buildRouteSteps("token", `route:${IN_HUB_POOL}:${DIRECT_POOL}`, IN, OUT), /does not connect/);
  // the first pool does not hold the input token
  await assert.rejects(buildRouteSteps("token", ROUTE_ID, OUT, IN), /does not connect/);
  // the same pool for both hops
  await assert.rejects(buildRouteSteps("token", `route:${IN_HUB_POOL}:${IN_HUB_POOL}`, IN, OUT), /Invalid route/);
});

test("a route through a token that is not a configured hub is refused", async (t) => {
  withConfig(t, { tokenRouter: ROUTER, tradeRouteHubs: ["7".repeat(40)] });
  mockRoutePools(t);
  await assert.rejects(buildRouteSteps("token", ROUTE_ID, IN, OUT), /does not connect/);
});

test("a stable hop the pool factory never recorded is refused", async (t) => {
  withConfig(t, { tokenRouter: ROUTER });
  mockRoutePools(t);
  t.mock.method(swappingHelper, "fetchFactoryPools", async () => new Map());
  await assert.rejects(buildRouteSteps("token", ROUTE_ID, IN, OUT), /not registered with the pool factory/);
});

test("a routed swap is refused while no TokenRouter is configured", async (t) => {
  withConfig(t, { tokenRouter: "" });
  await assert.rejects(
    executeTradeSwap("token", { poolAddress: ROUTE_ID, tokenIn: IN, tokenOut: OUT, amountIn: "1", minAmountOut: "1" }, USER),
    /Multi-hop trading is not available/
  );
});
