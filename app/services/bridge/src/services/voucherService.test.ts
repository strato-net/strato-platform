import "../test/setupEnv";
import assert from "node:assert/strict";
import test from "node:test";
import * as api from "../utils/api";
import * as stratoHelper from "../utils/stratoHelper";
import * as cirrusService from "./cirrusService";
import * as bridgeService from "./bridgeService";
import { mintVouchersForDeposits } from "./voucherService";

const USDST = "937efa7e3a77e20bbdbd7c0d32b6514f368c1010";
const USDC = "6aeacaa19c68e53035bf495d15e0a328fc600ba8";
const SAVE_USDST = "22550671fcad04a213697ac7ae4f4366e96446ed";
const WAD = 10n ** 18n;

type Seen = {
  priced: string[][];
  balanceLookups: string[][];
  minted: any[][];
  confirmed: number;
};

const withStubs = async (
  stubs: {
    prices?: () => Promise<Map<string, bigint>>;
    balances?: () => Promise<Map<string, bigint>>;
    mint?: () => Promise<any>;
    confirm?: () => Promise<any>;
  },
  run: (seen: Seen) => Promise<void>,
) => {
  const seen: Seen = { priced: [], balanceLookups: [], minted: [], confirmed: 0 };
  const originals = {
    prices: cirrusService.getOraclePrices,
    balances: cirrusService.getVoucherBalances,
    governed: stratoHelper.executeGoverned,
  };
  (cirrusService as any).getOraclePrices = async (tokens: string[]) => {
    seen.priced.push(tokens);
    return stubs.prices ? stubs.prices() : new Map();
  };
  (cirrusService as any).getVoucherBalances = async (recipients: string[]) => {
    seen.balanceLookups.push(recipients);
    return stubs.balances ? stubs.balances() : new Map();
  };
  (stratoHelper as any).executeGoverned = async (inputs: any) => {
    const list = Array.isArray(inputs) ? inputs : [inputs];
    if (list[0].method === "confirmDepositBatch") {
      seen.confirmed += 1;
      return stubs.confirm ? stubs.confirm() : { status: "Success", hash: "c0" };
    }
    seen.minted.push(list);
    return stubs.mint ? stubs.mint() : { status: "Success", hash: "m0" };
  };
  try {
    await run(seen);
  } finally {
    (cirrusService as any).getOraclePrices = originals.prices;
    (cirrusService as any).getVoucherBalances = originals.balances;
    (stratoHelper as any).executeGoverned = originals.governed;
  }
};

const dep = (recipient: string, token: string, units: bigint) => ({
  stratoRecipient: recipient,
  stratoToken: token,
  stratoTokenAmount: units.toString(),
});

test("queries oracle for all tokens including USDST and tops up only recipients below cap", async () => {
  await withStubs(
    {
      prices: async () => new Map([[USDC, 999_800_000_000_000_000n]]),
      balances: async () =>
        new Map([
          ["partial", 4n * WAD],
          ["full", 10n * WAD],
        ]),
    },
    async (seen) => {
      await mintVouchersForDeposits([
        dep("small", USDC, WAD / 100n),
        dep("newuser", USDC, 6n * WAD),
        dep("partial", USDST, 5n * WAD),
        dep("full", USDC, 100n * WAD),
      ]);
      assert.deepEqual(seen.priced, [[USDC, USDC, USDST, USDC]]);
      assert.deepEqual(seen.balanceLookups, [["newuser", "partial", "full"]]);
      assert.equal(seen.minted.length, 1);
      assert.deepEqual(
        seen.minted[0].map((tx) => [tx.args.to, tx.args.amount]),
        [
          ["newuser", (10n * WAD).toString()],
          ["partial", (6n * WAD).toString()],
        ],
      );
    },
  );
});

test("skips minting when all eligible recipients are already at or above the 10-voucher cap", async () => {
  await withStubs(
    {
      prices: async () => new Map([[USDC, WAD]]),
      balances: async () => new Map([["capped", 10n * WAD]]),
    },
    async (seen) => {
      await mintVouchersForDeposits([dep("capped", USDC, 50n * WAD)]);
      assert.equal(seen.minted.length, 0);
    },
  );
});

test("fails closed when oracle read or voucher balance read throws", async () => {
  await withStubs(
    {
      prices: async () => {
        throw new Error("cirrus down");
      },
    },
    async (seen) => {
      await mintVouchersForDeposits([dep("big", USDC, 1000n * WAD)]);
      assert.equal(seen.balanceLookups.length, 0);
      assert.equal(seen.minted.length, 0);
    },
  );

  await withStubs(
    {
      prices: async () => new Map([[USDC, WAD]]),
      balances: async () => {
        throw new Error("balance read failed");
      },
    },
    async (seen) => {
      await mintVouchersForDeposits([dep("big", USDC, 1000n * WAD)]);
      assert.equal(seen.balanceLookups.length, 1);
      assert.equal(seen.minted.length, 0);
    },
  );
});

test("mints nothing for an unpriced token and does not throw when mint reverts", async () => {
  await withStubs({ prices: async () => new Map() }, async (seen) => {
    await mintVouchersForDeposits([dep("saver", SAVE_USDST, 1000n * WAD)]);
    assert.equal(seen.balanceLookups.length, 0);
    assert.equal(seen.minted.length, 0);
  });

  await withStubs(
    {
      prices: async () => new Map([[USDC, WAD]]),
      balances: async () => new Map(),
      mint: async () => {
        throw new Error("solidity require failed: nope");
      },
    },
    async (seen) => {
      await mintVouchersForDeposits([dep("big", USDC, 30n * WAD)]);
      assert.equal(seen.minted.length, 1);
    },
  );
});

test("confirmDepositBatch still confirms when voucher path fails, and skips vouchers on MB: bad state", async () => {
  const deposit = {
    externalChainId: 8453,
    externalTxHash: "0xabc",
    verified: true,
    ...dep("big", USDC, 30n * WAD),
  };
  await withStubs(
    {
      prices: async () => {
        throw new Error("cirrus down");
      },
    },
    async (seen) => {
      await bridgeService.confirmDepositBatch([deposit]);
      assert.equal(seen.confirmed, 1);
      assert.equal(seen.minted.length, 0);
    },
  );
  await withStubs(
    {
      prices: async () => new Map([[USDC, WAD]]),
      confirm: async () => {
        throw new Error("solidity require failed: MB: bad state");
      },
    },
    async (seen) => {
      await bridgeService.confirmDepositBatch([deposit]);
      assert.equal(seen.confirmed, 1);
      assert.equal(seen.minted.length, 0);
    },
  );
});

test("getOraclePrices normalizes keys, drops invalid rows, and throws on non-array reply", async () => {
  const original = api.cirrus.get;
  const calls: any[] = [];
  try {
    (api.cirrus as any).get = async (url: string, opts: any) => {
      calls.push([url, opts.params]);
      return [
        { key: USDC, value: "999800000000000000" },
        { key: "aa", value: "0" },
        { key: "bb", value: "not-a-number" },
        { key: "cc", value: null },
        { key: "dd", value: "-5" },
      ];
    };
    const prices = await cirrusService.getOraclePrices([`0x${USDC.toUpperCase()}`, USDC, " "]);
    assert.deepEqual([...prices.entries()], [[USDC, 999_800_000_000_000_000n]]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0][1].key, `in.(${USDC})`);

    (api.cirrus as any).get = async () => ({ message: "error" });
    await assert.rejects(() => cirrusService.getOraclePrices([USDC]), /Unexpected Cirrus response/);
  } finally {
    (api.cirrus as any).get = original;
  }
});

test("getVoucherBalances parses balances and fails closed on non-array or malformed rows", async () => {
  const original = api.cirrus.get;
  try {
    (api.cirrus as any).get = async () => [
      { key: "0xAAAA", value: "3000000000000000000" },
    ];
    const balances = await cirrusService.getVoucherBalances(["0xAAAA", "aaaa", "0xbbbb"]);
    assert.deepEqual([...balances.entries()], [["aaaa", 3n * WAD]]);

    (api.cirrus as any).get = async () => ({ message: "error" });
    await assert.rejects(() => cirrusService.getVoucherBalances(["aaaa"]), /Unexpected Cirrus response/);

    (api.cirrus as any).get = async () => [{ key: "aaaa", value: "bad" }];
    await assert.rejects(() => cirrusService.getVoucherBalances(["aaaa"]), /Malformed voucher balance/);
  } finally {
    (api.cirrus as any).get = original;
  }
});
