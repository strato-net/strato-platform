import { describe, expect, it } from "vitest";
import { getAbsoluteMaxAllocations } from "@/components/cdp/v2/MintService";
import type { VaultCandidate } from "@/components/cdp/v2/cdpTypes";

const WAD = 10n ** 18n;

/** A vault with far more collateral than its 10,000 debt ceiling can use. */
const candidate = (globalDebt: bigint): VaultCandidate => ({
  vaultConfig: {
    assetAddress: "2222222222222222222222222222222222222222",
    symbol: "WBTC",
    unitScale: WAD,
    minCR: (15n * WAD) / 10n,
    liquidationRatio: (15n * WAD) / 10n,
    stabilityFeeRate: 10n ** 27n,
    debtFloor: 0n,
    debtCeiling: 10000n * WAD,
  },
  oraclePrice: WAD,
  currentCollateral: 1000000n * WAD,
  potentialCollateral: 0n,
  currentDebt: 0n,
  globalDebt,
});

describe("getAbsoluteMaxAllocations", () => {
  it("caps the mint at the room left under the debt ceiling", () => {
    const { allocations, debtCeilingHit } = getAbsoluteMaxAllocations([candidate(9000n * WAD)]);
    expect(allocations.map((a) => a.mintAmount)).toEqual([1000n * WAD]);
    expect(debtCeilingHit).toBe(true);
  });

  it("allocates nothing once the asset's debt is at or over its ceiling", () => {
    for (const globalDebt of [10000n * WAD, 11000n * WAD]) {
      const { allocations, debtCeilingHit } = getAbsoluteMaxAllocations([candidate(globalDebt)]);
      expect(allocations).toEqual([]);
      expect(debtCeilingHit).toBe(true);
    }
  });
});
