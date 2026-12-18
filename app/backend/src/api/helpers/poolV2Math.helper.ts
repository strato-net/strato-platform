/**
 * V2 constant-product pool math — exact BigInt port of Pool.sol's getInputPrice
 * path (fee floored at bps/10000 of the input, then floor-division AMM output).
 * Mirrors the client-side calculateSwapOutput/calculateSwapInput non-stable
 * branches in app/ui/src/helpers/swapCalculations.ts, so quotes are
 * bit-identical to what execution computes for the same reserves.
 */

const BPS_DENOMINATOR = 10000n;

export interface V2QuoteResult {
  amountIn: bigint;
  amountOut: bigint;
  /** fee withheld from the input, wei */
  feeAmount: bigint;
}

/** exact input: how much comes out for a given gross input */
export function getV2QuoteExactIn(
  amountIn: bigint,
  reserveIn: bigint,
  reserveOut: bigint,
  feeBps: bigint
): V2QuoteResult {
  if (amountIn <= 0n) throw new Error("Cannot swap 0 tokens");
  if (reserveIn <= 0n || reserveOut <= 0n) throw new Error("Invalid pool reserves");

  const feeAmount = (amountIn * feeBps) / BPS_DENOMINATOR;
  const netInput = amountIn - feeAmount;
  const amountOut = (netInput * reserveOut) / (reserveIn + netInput);

  return { amountIn, amountOut, feeAmount };
}

/** exact output: smallest gross input that yields at least amountOut (ceil on both steps) */
export function getV2QuoteExactOut(
  amountOut: bigint,
  reserveIn: bigint,
  reserveOut: bigint,
  feeBps: bigint
): V2QuoteResult {
  if (amountOut <= 0n) throw new Error("Cannot request 0 tokens out");
  if (reserveIn <= 0n || reserveOut <= 0n) throw new Error("Invalid pool reserves");
  if (amountOut >= reserveOut) throw new Error("Desired output amount exceeds pool reserves");

  // ceil to beat the contract's floor division
  const denominator = reserveOut - amountOut;
  const netInput = (reserveIn * amountOut + denominator - 1n) / denominator;

  // gross up for the fee, again ceiling: gross * (1 - fee) >= netInput
  const feeComplement = BPS_DENOMINATOR - feeBps;
  const amountIn = (netInput * BPS_DENOMINATOR + feeComplement - 1n) / feeComplement;

  return { amountIn, amountOut, feeAmount: amountIn - netInput };
}

/** LP locked at the dead address by the first deposit into a pool (Pool.MINIMUM_LIQUIDITY) */
const MINIMUM_LIQUIDITY = 1000n;

export interface V2AddLiquidityQuote {
  /** token A the pool takes for tokenBAmount */
  tokenAAmount: bigint;
  /** LP minted to the depositor */
  lpOut: bigint;
}

/**
 * exact port of Pool._addLiquidity: a pool with LP supply takes token A at its
 * ratio and mints the smaller of the two shares; an empty pool takes
 * maxTokenAAmount and mints tokenBAmount less the locked minimum
 */
export function getV2AddLiquidityQuote(
  tokenBAmount: bigint,
  maxTokenAAmount: bigint,
  reserveA: bigint,
  reserveB: bigint,
  lpSupply: bigint
): V2AddLiquidityQuote {
  if (lpSupply === 0n) {
    return {
      tokenAAmount: maxTokenAAmount,
      lpOut: tokenBAmount > MINIMUM_LIQUIDITY ? tokenBAmount - MINIMUM_LIQUIDITY : 0n,
    };
  }
  if (reserveA <= 0n || reserveB <= 0n) throw new Error("Invalid pool reserves");

  const tokenAAmount = (tokenBAmount * reserveA) / reserveB;
  const lpForA = (tokenAAmount * lpSupply) / reserveA;
  const lpForB = (tokenBAmount * lpSupply) / reserveB;

  return { tokenAAmount, lpOut: lpForA < lpForB ? lpForA : lpForB };
}

/** Babylonian integer square root, as Pool._sqrt */
function sqrt(y: bigint): bigint {
  if (y <= 3n) return y === 0n ? 0n : 1n;
  let z = y;
  let x = y / 2n + 1n;
  while (x < z) {
    z = x;
    x = (y / x + x) / 2n;
  }
  return z;
}

/**
 * exact port of Pool._addLiquiditySingleToken: LP minted for amountIn of one
 * token, part of which the pool swaps for the other. feeBps is 0 for a pool
 * with zap swap fees off; lpShareBps is the part of the fee left in the pool.
 */
export function getV2SingleTokenLiquidityQuote(
  amountIn: bigint,
  reserveIn: bigint,
  reserveOut: bigint,
  lpSupply: bigint,
  feeBps: bigint,
  lpShareBps: bigint
): bigint {
  if (amountIn <= 0n) throw new Error("Cannot deposit 0 tokens");
  if (reserveIn <= 0n || reserveOut <= 0n || lpSupply <= 0n) throw new Error("Invalid pool reserves");

  const a = BPS_DENOMINATOR - feeBps;
  const b = BPS_DENOMINATOR;
  const swapAmount =
    (sqrt(reserveIn * (amountIn * 4n * a * b + reserveIn * (a + b) * (a + b))) - reserveIn * (a + b)) / (2n * a);

  const feeAmount = (swapAmount * feeBps) / BPS_DENOMINATOR;
  const protocolFee = feeAmount - (feeAmount * lpShareBps) / BPS_DENOMINATOR;
  const netInput = swapAmount - feeAmount;
  const amountOut = (netInput * reserveOut) / (reserveIn + netInput);

  // reserves after the swap leg, and the input-side amount that pairs with amountOut at that ratio
  const postIn = reserveIn + swapAmount - protocolFee;
  const postOut = reserveOut - amountOut;
  const pairedIn = (amountOut * postIn) / postOut;

  const lpForIn = (pairedIn * lpSupply) / postIn;
  const lpForOut = (amountOut * lpSupply) / postOut;

  return lpForIn < lpForOut ? lpForIn : lpForOut;
}
