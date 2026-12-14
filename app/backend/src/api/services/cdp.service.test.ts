import assert from "node:assert/strict";
import test from "node:test";
import { cirrus } from "../../utils/appApiHelper";
import { getMaxLiquidatable } from "./cdp.service";
import { constants } from "../../config/constants";
import * as tokensService from "./tokens.service";
import { getAssetDebtInfo, getMaxMint, getVaultCandidates, getVaults } from "./cdp.service";

test("getMaxLiquidatable quotes the engine's cap and, with the close factor lifted, covers the whole debt", async (t) => {
  const borrower = "1111111111111111111111111111111111111111";
  const asset = "2222222222222222222222222222222222222222";
  const wad = 10n ** 18n;
  const ray = 10n ** 27n;
  const now = 1800000000;
  let vault = { collateral: 0n, scaledDebt: 0n, price: wad, debtFloor: wad, stabilityFeeRate: ray, lastAccrual: now };

  t.mock.method(Date, "now", () => now * 1000);
  t.mock.method(cirrus, "get", async (_token: string, path: string) => {
    if (path === `/${constants.CDPRegistry}`) {
      return {
        data: [{
          cdpEngine: {
            address: "4444444444444444444444444444444444444444",
            collateralConfigs: [{
              asset,
              CollateralConfig: {
                unitScale: wad.toString(),
                liquidationRatio: "1500000000000000000",
                liquidationPenaltyBps: "1000",
                closeFactorBps: "5000",
                stabilityFeeRate: vault.stabilityFeeRate.toString(),
                debtFloor: vault.debtFloor.toString(),
              },
            }],
            collateralGlobalStates: [{
              asset,
              CollateralGlobalState: { rateAccumulator: ray.toString(), lastAccrual: vault.lastAccrual.toString() },
            }],
          },
          cdpVault: { address: "5555555555555555555555555555555555555555" },
          priceOracle: { prices: [{ asset, value: vault.price.toString() }] },
        }],
      };
    }

    if (path === `/${constants.CDPEngine}-vaults`) {
      return {
        data: [{ user: borrower, asset, Vault: { collateral: vault.collateral.toString(), scaledDebt: vault.scaledDebt.toString() } }],
      };
    }

    if (path === `/${constants.Token}`) {
      return { data: [{ address: asset, _symbol: "WBTC", customDecimals: 18 }] };
    }

    assert.fail(`Unexpected Cirrus path: ${path}`);
  });

  const maxFor = async (next: Partial<typeof vault>) => {
    vault = { ...vault, ...next };
    const max = await getMaxLiquidatable("access-token", borrower, { collateralAsset: asset, borrower });
    return { maxAmount: BigInt(max.maxAmount), debtToCover: BigInt(max.debtToCover), maxPartialAmount: BigInt(max.maxPartialAmount) };
  };

  // Underwater: collateral / 1.10 is below the debt, so the engine's cap is the coverage cap
  assert.deepEqual(
    await maxFor({ collateral: 8271442889426571923316n, scaledDebt: 12781877101919637972668n, price: 1498942923816957502n }),
    { maxAmount: 11271291626238226212260n, debtToCover: 12781877101919637972668n + 100000n, maxPartialAmount: 11270291626238226212260n }
  );

  // Solvent, but the close factor would leave less than the floor: the engine's cap is the debt with an hour of interest,
  // and debtToCover allows for a further day of it
  assert.deepEqual(
    await maxFor({
      collateral: 8000n * wad,
      scaledDebt: 6000n * wad,
      price: wad,
      debtFloor: 4000n * wad,
      stabilityFeeRate: 1000000001090862085746321864n,
      lastAccrual: now - 3600,
    }),
    { maxAmount: 6000023562667305755185n, debtToCover: 6000589094443444218686n + 100000n, maxPartialAmount: 2000023562667305755185n }
  );

  // Solvent and above the floor: the 50% close factor applies, to the wei
  assert.deepEqual(
    await maxFor({ collateral: 17000n * wad, scaledDebt: 12781877101919637972668n, debtFloor: wad, stabilityFeeRate: ray, lastAccrual: now }),
    { maxAmount: 6390938550959818986334n + 100000n, debtToCover: 6390938550959818986334n + 100000n, maxPartialAmount: 6390938550959818986334n + 100000n }
  );
});

test("getVaults reads the registry once and all vault tokens in one query", async (t) => {
  const user = "1111111111111111111111111111111111111111";
  const known = "2222222222222222222222222222222222222222";
  const unknown = "3333333333333333333333333333333333333333";
  const collateralConfig = {
    unitScale: "1000000000000000000",
    liquidationRatio: "1500000000000000000",
    stabilityFeeRate: "1000000000000000000000000000",
  };
  const paths: string[] = [];

  t.mock.method(cirrus, "get", async (_token: string, path: string, request?: any) => {
    paths.push(path);

    if (path === `/${constants.CDPRegistry}`) {
      return {
        data: [{
          cdpEngine: {
            address: "4444444444444444444444444444444444444444",
            collateralConfigs: [known, unknown].map((asset) => ({ asset, CollateralConfig: collateralConfig })),
          },
        }],
      };
    }

    if (path === `/${constants.CDPEngine}-vaults`) {
      return {
        data: [known, unknown].map((asset) => ({ user, asset, Vault: { collateral: "1", scaledDebt: "0" } })),
      };
    }

    if (path === `/${constants.Token}`) {
      assert.equal(request.params.address, `in.(${known},${unknown})`);
      return { data: [{ address: known, _symbol: "WBTC", customDecimals: 8 }] };
    }

    assert.fail(`Unexpected Cirrus path: ${path}`);
  });

  const vaults = await getVaults("access-token", user);

  assert.deepEqual(
    vaults.map((vault) => [vault.asset, vault.symbol, vault.collateralAmountDecimals]),
    [[known, "WBTC", 8], [unknown, "UNKNOWN", 18]]
  );
  assert.equal(paths.filter((path) => path === `/${constants.Token}`).length, 1);
  assert.equal(paths.filter((path) => path === `/${constants.CDPRegistry}`).length, 1);
});

test("ceiling figures count bad debt", async (t) => {
  const user = "1111111111111111111111111111111111111111";
  const asset = "2222222222222222222222222222222222222222";
  const wad = (n: number) => (BigInt(n) * 10n ** 18n).toString();
  const ray = "1000000000000000000000000000";

  t.mock.method(tokensService, "getBalance", async () => [{ address: asset, balance: "0", price: wad(1) }]);
  t.mock.method(cirrus, "get", async (_token: string, path: string) => {
    if (path === `/${constants.CDPRegistry}`) {
      return {
        data: [{
          cdpEngine: {
            address: "4444444444444444444444444444444444444444",
            collateralConfigs: [{
              asset,
              CollateralConfig: {
                unitScale: wad(1),
                liquidationRatio: "1500000000000000000",
                minCR: "1500000000000000000",
                stabilityFeeRate: ray,
                debtFloor: "0",
                debtCeiling: wad(10000),
              },
            }],
            collateralGlobalStates: [{ asset, CollateralGlobalState: { totalScaledDebt: wad(5000), rateAccumulator: ray } }],
            isSupportedAsset: [{ asset, value: true }],
            badDebtUSDST: [{ asset, value: wad(4000) }],
          },
          priceOracle: { prices: [{ asset, value: wad(1) }] },
        }],
      };
    }

    if (path === `/${constants.CDPEngine}-vaults`) {
      return { data: [{ user, asset, Vault: { collateral: wad(1000000), scaledDebt: "0" } }] };
    }

    if (path === `/${constants.Token}`) {
      return { data: [{ address: asset, _symbol: "WBTC", customDecimals: 18 }] };
    }

    assert.fail(`Unexpected Cirrus path: ${path}`);
  });

  assert.equal((await getMaxMint("access-token", user, { asset })).maxAmount, wad(1000));
  assert.equal((await getAssetDebtInfo("access-token", user, { asset })).currentTotalDebt, wad(9000));
  assert.equal((await getVaultCandidates("access-token", user)).existingVaults[0].globalDebt, wad(9000));
});
