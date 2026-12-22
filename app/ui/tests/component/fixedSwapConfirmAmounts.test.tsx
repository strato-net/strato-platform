// @vitest-environment jsdom
import { afterEach, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { TooltipProvider } from "@/components/ui/tooltip";
import FixedSwapWidget from "@/components/swap/FixedSwapWidget";
import type { Pool, SwapToken } from "@/interface";

/**
 * These tests render the real price-tracking swap widget and its confirmation
 * dialog against a real pool shape; only the widget's data sources are replaced.
 */

const USDST = { address: "usdst", _symbol: "USDST", _name: "USDST", balance: "20000000000000000000", poolBalance: "15369095326000000000000" } as unknown as SwapToken;
const ETHST = { address: "ethst", _symbol: "ETHST", _name: "ETHST", balance: "0", poolBalance: "7541581000000000000" } as unknown as SwapToken;
const POOL = {
  address: "pool", isStable: false, swapFeeRate: 30,
  aToBRatio: "0.00049", bToARatio: "2037.914034", oracleAToBRatio: "0", oracleBToARatio: "0",
  tokenA: USDST, tokenB: ETHST,
} as unknown as Pool;

const noop = vi.hoisted(() => async () => {});
const ctx = vi.hoisted(() => ({
  getPoolByTokenPair: async () => null as unknown,
  startPolling: () => {},
  stopPolling: () => {},
}));
ctx.getPoolByTokenPair = async () => POOL;

vi.mock("@/context/SwapContext", () => ({
  useSwapContext: () => ({
    swap: noop, getPoolByTokenPair: ctx.getPoolByTokenPair,
    refreshSwapHistory: noop, refetchSwappableTokens: noop,
  }),
}));
vi.mock("@/context/UserContext", () => ({ useUser: () => ({ userAddress: "me" }) }));
vi.mock("@/context/UserTokensContext", () => ({ useUserTokens: () => ({ fetchTokens: noop }) }));
vi.mock("@/context/TokenContext", () => ({
  useTokenContext: () => ({ feeQuote: null, fetchUsdstBalance: noop }),
}));
vi.mock("@/context/LendingContext", () => ({
  useLendingContext: () => ({ refreshLoans: noop, refreshCollateral: noop }),
}));
vi.mock("@/hooks/use-toast", () => ({ useToast: () => ({ toast: vi.fn() }) }));
vi.mock("@/hooks/useSmartPolling", () => ({
  usePoolPolling: () => ({ startPolling: ctx.startPolling, stopPolling: ctx.stopPolling }),
}));

afterEach(cleanup);

const openConfirmation = async (initialFromAmount: string) => {
  render(
    <TooltipProvider>
      <FixedSwapWidget fromAsset={USDST} toAsset={ETHST} initialFromAmount={initialFromAmount} />
    </TooltipProvider>
  );
  const button = screen.getByRole("button", { name: "Swap Assets" }) as HTMLButtonElement;
  await waitFor(() => expect(button.disabled).toBe(false));
  fireEvent.click(button);
  return screen.findByRole("dialog");
};

it("shows a dust swap's amounts instead of rounding them to 0", async () => {
  const dialog = await openConfirmation("0.000000001");

  expect(dialog.textContent).toContain("You pay:0.000000001 USDST");
  expect(dialog.textContent).toMatch(/You receive:0\.0000000000004\d+ ETHST/);
  expect(dialog.textContent).toMatch(/Minimum received \(after slippage\):0\.0000000000004\d+ ETHST/);
  expect(dialog.textContent).not.toMatch(/:0 (USDST|ETHST)/);
});

it("keeps an everyday swap's amounts grouped", async () => {
  const dialog = await openConfirmation("1500");

  expect(dialog.textContent).toContain("You pay:1,500 USDST");
  expect(dialog.textContent).toMatch(/You receive:0\.6\d+ ETHST/);
});
