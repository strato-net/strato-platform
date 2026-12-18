import assert from "node:assert/strict";
import test from "node:test";
import type { RawGetPool } from "@strato/shared-types";
import { filterRegisteredPools } from "../helpers/swapping.helper";
import { getV2AddLiquidityQuote, getV2SingleTokenLiquidityQuote } from "../helpers/poolV2Math.helper";

const TOKEN_A = "a".repeat(40);
const TOKEN_B = "b".repeat(40);
const REGISTERED_POOL = "c".repeat(40);
const LOOKALIKE_POOL = "d".repeat(40);

const pool = (address: string): RawGetPool => ({
  address,
  tokenA: { address: TOKEN_A },
  tokenB: { address: TOKEN_B },
} as RawGetPool);

test("only pools listed in PoolFactory allPools are accepted", () => {
  const rows = [{ value: `0x${REGISTERED_POOL.toUpperCase()}` }];

  assert.deepEqual(
    filterRegisteredPools([pool(REGISTERED_POOL), pool(LOOKALIKE_POOL)], rows),
    [pool(REGISTERED_POOL)]
  );
});

test("allPools membership validates multi-token pools without pair entries", () => {
  const registered = { address: REGISTERED_POOL, coins: [TOKEN_A, TOKEN_B, "e".repeat(40)] };
  const lookalike = { address: LOOKALIKE_POOL, coins: [TOKEN_A, TOKEN_B, "f".repeat(40)] };

  assert.deepEqual(
    filterRegisteredPools([registered, lookalike], [{ value: REGISTERED_POOL }]),
    [registered]
  );
});

// Reserves, LP supply and results of deposits made on helium's ETH-USDST pool (swap fee 30 bps, 70% of it to LPs)
test("V2 two-token deposit quote is what the pool takes and mints", () => {
  assert.deepEqual(
    getV2AddLiquidityQuote(10n ** 18n, 12156134972873487n, 777346244924346940524n, 65225762266722218179001n, 222391318077792006771658n),
    { tokenAAmount: 11917779385170086n, lpOut: 3409562576952123689n }
  );
});

test("V2 single-token deposit quote is what the pool mints, in both directions", () => {
  assert.equal(
    getV2SingleTokenLiquidityQuote(10n ** 18n, 65226762266722218179001n, 777358162703732110610n, 222394727640368958895347n, 30n, 7000n),
    1702213750847638117n
  );
  assert.equal(
    getV2SingleTokenLiquidityQuote(3n * 10n ** 14n, 777358162703732110610n, 65227761816044482013892n, 222396429854119806533464n, 30n, 7000n),
    42849420632949858n
  );
});

test("the first V2 deposit takes the offered token A and mints token B less the locked minimum", () => {
  assert.deepEqual(
    getV2AddLiquidityQuote(3n * 10n ** 18n, 10n ** 15n, 0n, 0n, 0n),
    { tokenAAmount: 10n ** 15n, lpOut: 3n * 10n ** 18n - 1000n }
  );
  assert.equal(getV2AddLiquidityQuote(1000n, 1000n, 0n, 0n, 0n).lpOut, 0n);
});
