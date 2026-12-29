// @vitest-environment jsdom
import { afterEach, describe, expect, it } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";
import { PoolSelector } from "@/components/swap/PoolSelector";
import type { TradePool, TradePoolSide, TradeQuote } from "@/interface";

const WAD = 10n ** 18n;
const side = (address: string, symbol: string): TradePoolSide => ({
  address,
  symbol,
  name: symbol,
  decimals: 18,
  poolBalance: (1000n * WAD).toString(),
});
const USDT = side("1".repeat(40), "USDT");
const USDST = side("2".repeat(40), "USDST");
const ETH = side("3".repeat(40), "ETH");
const ROUTE_ID = `route:${"a".repeat(40)}:${"b".repeat(40)}`;

const routePool: TradePool = {
  address: ROUTE_ID,
  poolType: "route",
  poolLabel: "Via USDST",
  feeBps: 35,
  tokenIn: USDT,
  tokenOut: ETH,
  spotRateWad: (WAD / 3000n).toString(),
  totalLiquidityUSD: 50_000,
  isPaused: false,
  isDisabled: false,
  route: [
    { poolAddress: "a".repeat(40), poolType: "stable", poolLabel: "Stable", tokenIn: USDT, tokenOut: USDST, feeBps: 5 },
    { poolAddress: "b".repeat(40), poolType: "v2", poolLabel: "V2", tokenIn: USDST, tokenOut: ETH, feeBps: 30 },
  ],
};

const routeQuote: TradeQuote = {
  poolAddress: ROUTE_ID,
  poolType: "route",
  poolLabel: "Via USDST",
  tokenIn: USDT.address,
  tokenOut: ETH.address,
  exactOut: false,
  amountIn: (3000n * WAD).toString(),
  amountOut: (WAD * 99n / 100n).toString(),
  feeAmount: "0",
  feeBps: 35,
  priceImpact: 0.4,
  poolTvlUsd: 50_000,
  route: routePool.route,
};

const renderSelector = (hasAmount: boolean) =>
  render(
    <PoolSelector
      pools={[routePool]}
      quotes={[routeQuote]}
      bestPoolAddress={ROUTE_ID}
      selectedPoolAddress={ROUTE_ID}
      hasAmount={hasAmount}
      hasQuoteResponse
      exactOut={false}
      tokenInSymbol="USDT"
      tokenOutSymbol="ETH"
      onSelect={() => {}}
    />
  );

describe("PoolSelector route card", () => {
  afterEach(cleanup);

  it("shows the route label, its kind and the hop path", () => {
    renderSelector(false);
    expect(screen.getByText("Via USDST")).toBeTruthy();
    expect(screen.getByText("Multi-hop route")).toBeTruthy();
    expect(screen.getByText("USDT → USDST → ETH")).toBeTruthy();
    expect(screen.getByText("$50,000 TVL")).toBeTruthy();
  });

  it("shows the route's end-to-end quote and best-rate badge", () => {
    renderSelector(true);
    expect(screen.getByText("Best rate")).toBeTruthy();
    expect(screen.getByText(/≈ 0\.99 ETH/)).toBeTruthy();
  });
});
