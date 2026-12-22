// @vitest-environment jsdom
import type { ReactNode } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import SwapWidget from "@/components/swap/SwapWidget";
import { formatAmountFullPrecision } from "@/utils/numberUtils";

/**
 * These tests render the real Trade widget and its confirmation dialog. Only
 * the widget's data sources and the panels around the dialog are replaced.
 */

const USDST = { address: "usdst", _symbol: "USDST", _name: "USDST", balance: "20000000000000000000" };
const ETHST = { address: "ethst", _symbol: "ETHST", _name: "ETHST", balance: "0" };

const trade = vi.hoisted(() => ({
  inputAmount: "",
  outputAmount: "",
  inputAmountWei: 0n,
  minAmountOutWei: 0n,
}));
const toast = vi.hoisted(() => vi.fn());
const mutateAsync = vi.hoisted(() => vi.fn(async () => ({})));
const noop = vi.hoisted(() => async () => {});

vi.mock("@/context/TradeFormContext", () => ({
  useTradeForm: () => ({
    state: {
      tokenIn: USDST, tokenOut: ETHST, typedValue: trade.inputAmount,
      independentField: "input", selectedPoolAddress: null, slippage: "auto",
    },
    dispatch: vi.fn(),
  }),
}));
vi.mock("@/context/TokenContext", () => ({
  useTokenContext: () => ({ feeQuote: null, fetchUsdstBalance: noop }),
}));
vi.mock("@/context/UserTokensContext", () => ({ useUserTokens: () => ({ fetchTokens: noop }) }));
vi.mock("@/context/LendingContext", () => ({
  useLendingContext: () => ({ refreshLoans: noop, refreshCollateral: noop }),
}));
vi.mock("@/hooks/use-toast", () => ({ useToast: () => ({ toast }) }));
vi.mock("@/hooks/trade/useTradeTokens", () => ({
  useTradeTokens: () => ({ data: [USDST, ETHST] }),
  useTradePairableTokens: () => ({ data: [ETHST], isLoading: false }),
}));
vi.mock("@/hooks/trade/useTradeSwap", () => ({ useTradeSwap: () => ({ mutateAsync, isPending: false }) }));
vi.mock("@/hooks/trade/useDerivedTradeInfo", () => ({
  useDerivedTradeInfo: () => ({
    pools: [], poolsLoading: false, poolsTransitioning: false, quoteResponse: undefined,
    quoteLoading: false, hasQuoteResponse: true, activePoolAddress: "pool", activePool: undefined,
    displayPool: undefined, activeQuote: { amountIn: "0", amountOut: "0" }, bestPoolAddress: "pool",
    typedValueWei: trade.inputAmountWei, exactOut: false,
    inputAmount: trade.inputAmount, outputAmount: trade.outputAmount,
    inputAmountWei: trade.inputAmountWei, outputAmountWei: 0n,
    exchangeRate: "0.00049", invertedExchangeRate: "2,037.914034",
    oracleExchangeRate: undefined, invertedOracleExchangeRate: undefined,
    priceImpact: 0.3, slippagePercent: 4, minAmountOutWei: trade.minAmountOutWei,
    insufficientBalance: false, exceedsPoolLiquidity: false,
  }),
}));
vi.mock("@/components/swap/TokenInputPanel", () => ({
  TokenInputPanel: () => null,
  LoadingSpinner: () => null,
}));
vi.mock("@/components/swap/PoolSelector", () => ({ PoolSelector: () => null }));
vi.mock("@/components/swap/SlippageControl", () => ({ SlippageControl: () => null }));
vi.mock("@/components/swap/SwapDetails", () => ({
  SwapDetails: ({ children }: { children: ReactNode }) => <div>{children}</div>,
}));
vi.mock("@/components/rewards/RewardsWidget", () => ({ RewardsWidget: () => null }));

afterEach(() => {
  cleanup();
  toast.mockClear();
});

const openConfirmation = async (amounts: typeof trade) => {
  Object.assign(trade, amounts);
  render(<SwapWidget />);
  fireEvent.click(screen.getByRole("button", { name: "Trade Assets" }));
  return screen.findByRole("dialog");
};

describe("trade confirmation", () => {
  it("shows a dust trade's amounts instead of rounding them to 0", async () => {
    const dialog = await openConfirmation({
      inputAmount: "0.000000001",
      outputAmount: "0.000000000000489712",
      inputAmountWei: 1_000_000_000n,
      minAmountOutWei: 470_123n,
    });

    expect(dialog.textContent).toContain("0.000000001 USDST");
    expect(dialog.textContent).toContain("0.000000000000489712 ETHST");
    expect(dialog.textContent).toContain("0.000000000000470123 ETHST");
    expect(dialog.textContent).not.toMatch(/\b0 (USDST|ETHST)/);
  });

  it("reports the traded amounts at full precision once the trade goes through", async () => {
    await openConfirmation({
      inputAmount: "0.000000001",
      outputAmount: "0.000000000000489712",
      inputAmountWei: 1_000_000_000n,
      minAmountOutWei: 470_123n,
    });
    fireEvent.click(screen.getByRole("button", { name: "Confirm Trade" }));

    await waitFor(() => expect(toast).toHaveBeenCalled());
    expect(toast.mock.calls[0][0].description).toBe(
      "Traded 0.000000001 USDST for 0.000000000000489712 ETHST"
    );
  });

  it("keeps everyday amounts grouped and free of trailing zeros", async () => {
    const dialog = await openConfirmation({
      inputAmount: "1234.50",
      outputAmount: "2.0",
      inputAmountWei: 1_234_500_000_000_000_000_000n,
      minAmountOutWei: 1_920_000_000_000_000_000n,
    });

    expect(dialog.textContent).toContain("1,234.5 USDST");
    expect(dialog.textContent).toContain("2 ETHST");
    expect(dialog.textContent).toContain("1.92 ETHST");
  });
});

describe("formatAmountFullPrecision", () => {
  it.each([
    ["0.000000001", "0.000000001"],
    ["0.000000000000489712", "0.000000000000489712"],
    ["1234567.123456789012345678", "1,234,567.123456789012345678"],
    ["1234.50", "1,234.5"],
    ["2.0", "2"],
    ["100", "100"],
    [".5", "0.5"],
    ["0", "0"],
    ["1,234.5", "1,234.5"],
    ["", ""],
  ])("formats %j as %j", (input, expected) => {
    expect(formatAmountFullPrecision(input)).toBe(expected);
  });
});
