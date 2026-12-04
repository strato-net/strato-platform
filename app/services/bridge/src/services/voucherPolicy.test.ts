import assert from "node:assert/strict";
import test from "node:test";
import {
  DEFAULT_VOUCHER_MIN_DEPOSIT_USD,
  DEFAULT_VOUCHER_MINT_COUNT,
  VOUCHER_WAD,
  computeVoucherTopUps,
  filterVoucherEligibleDeposits,
  parseUsdToWad,
  parseVoucherMintCount,
  resolveVoucherConfig,
} from "./voucherPolicy";

const USDST = "937efa7e3a77e20bbdbd7c0d32b6514f368c1010";
const USDC = "6aeacaa19c68e53035bf495d15e0a328fc600ba8";
const ETH = "93fb7295859b2d70199e0a4883b7c320cf874e6c";
const SAVE_USDST = "22550671fcad04a213697ac7ae4f4366e96446ed";

const wad = (whole: bigint): string => (whole * VOUCHER_WAD).toString();

test("uses safe defaults of 10 vouchers and $5 minimum", () => {
  assert.equal(DEFAULT_VOUCHER_MINT_COUNT, 10);
  assert.equal(DEFAULT_VOUCHER_MIN_DEPOSIT_USD, "5");
  assert.equal(parseVoucherMintCount(undefined), 10);
  assert.equal(parseVoucherMintCount(""), 10);
  assert.equal(parseUsdToWad(undefined), 5n * VOUCHER_WAD);
  assert.equal(parseUsdToWad(""), 5n * VOUCHER_WAD);
});

test("parses valid voucher config overrides and rejects invalid values", () => {
  assert.equal(parseVoucherMintCount("0"), 0);
  assert.equal(parseVoucherMintCount(" 5 "), 5);
  assert.throws(() => parseVoucherMintCount("-1"));
  assert.throws(() => parseVoucherMintCount("1.5"));
  assert.throws(() => parseVoucherMintCount("abc"));

  assert.equal(parseUsdToWad("0"), 0n);
  assert.equal(parseUsdToWad("5.5"), 5_500000000000000000n);
  assert.throws(() => parseUsdToWad("-10"));
  assert.throws(() => parseUsdToWad("1e2"));
  assert.throws(() => parseUsdToWad("1.0000000000000000001"));
});

test("resolveVoucherConfig falls back to defaults on invalid env values and warns on 0", () => {
  const errors: string[] = [];
  const warnings: string[] = [];
  const log = {
    error: (m: string) => errors.push(m),
    warn: (m: string) => warnings.push(m),
  };

  const invalid = resolveVoucherConfig("ten", "$25", log);
  assert.equal(invalid.mintCount, 10);
  assert.equal(invalid.minDepositUsd, "5");
  assert.equal(invalid.minDepositUsdWad, 5n * VOUCHER_WAD);
  assert.equal(errors.length, 2);
  assert.equal(warnings.length, 0);

  const disabled = resolveVoucherConfig("0", "0", log);
  assert.equal(disabled.mintCount, 0);
  assert.equal(disabled.minDepositUsdWad, 0n);
  assert.equal(warnings.length, 1);
});

test("filters out sub-minimum deposits and admits deposits at or above $5", () => {
  const prices = new Map<string, bigint>([
    [USDC, 999861000000000000n], // $0.999861
    [ETH, 2000_000000000000000000n], // $2000.00
  ]);
  const minUsdWad = parseUsdToWad("5");

  const result = filterVoucherEligibleDeposits(
    [
      // $0.01 USDC (below minimum)
      {
        stratoRecipient: "0x1111",
        stratoToken: USDC,
        stratoTokenAmount: "10000000000000000",
      },
      // 0.001 ETH ($2.00, below minimum)
      {
        stratoRecipient: "0x2222",
        stratoToken: ETH,
        stratoTokenAmount: "1000000000000000",
      },
      // $5.00 USDC at $0.999861 = $4.9993 < $5
      {
        stratoRecipient: "0x3333",
        stratoToken: USDC,
        stratoTokenAmount: wad(5n),
      },
      // $6.00 USDC = ~$5.999 >= $5
      {
        stratoRecipient: "0x4444",
        stratoToken: `0x${USDC.toUpperCase()}`,
        stratoTokenAmount: wad(6n),
      },
      // 0.004 ETH ($8.00) >= $5
      {
        stratoRecipient: "0x5555",
        stratoToken: ETH,
        stratoTokenAmount: "4000000000000000",
      },
    ],
    prices,
    minUsdWad,
    USDST,
  );

  assert.deepEqual(
    result.eligible.map((d) => d.stratoRecipient),
    ["0x4444", "0x5555"],
  );
  assert.equal(result.skippedBelowMinimum, 3);
  assert.equal(result.skippedUnpriced, 0);
});

test("prefers PriceOracle for USDST, falls back to $1 when absent, and fails closed on unpriced tokens", () => {
  const minUsdWad = parseUsdToWad("5");

  // Absent from oracle -> $1.00 fallback
  const fallbackRes = filterVoucherEligibleDeposits(
    [
      {
        stratoRecipient: "0xaaaa",
        stratoToken: `0x${USDST}`,
        stratoTokenAmount: wad(5n),
      },
      {
        stratoRecipient: "0xbbbb",
        stratoToken: USDST,
        stratoTokenAmount: "4999999999999999999",
      },
      {
        stratoRecipient: "0xcccc",
        stratoToken: SAVE_USDST,
        stratoTokenAmount: wad(1000n),
      },
    ],
    new Map(),
    minUsdWad,
    USDST,
  );
  assert.deepEqual(
    fallbackRes.eligible.map((d) => d.stratoRecipient),
    ["0xaaaa"],
  );
  assert.equal(fallbackRes.skippedBelowMinimum, 1);
  assert.equal(fallbackRes.skippedUnpriced, 1);

  // Oracle reports USDST depeg ($0.50) -> 5 USDST = $2.50 < $5
  const depegRes = filterVoucherEligibleDeposits(
    [
      {
        stratoRecipient: "0xaaaa",
        stratoToken: USDST,
        stratoTokenAmount: wad(5n),
      },
      {
        stratoRecipient: "0xdddd",
        stratoToken: USDST,
        stratoTokenAmount: wad(10n),
      },
    ],
    new Map([[USDST, 500_000_000_000_000_000n]]),
    minUsdWad,
    USDST,
  );
  assert.deepEqual(
    depegRes.eligible.map((d) => d.stratoRecipient),
    ["0xdddd"],
  );
  assert.equal(depegRes.skippedBelowMinimum, 1);
});

test("handles numeric runtime stratoTokenAmount safely and rejects hex strings", () => {
  const prices = new Map<string, bigint>([[USDC, VOUCHER_WAD]]);
  const result = filterVoucherEligibleDeposits(
    [
      {
        stratoRecipient: "0xnum",
        stratoToken: USDC,
        stratoTokenAmount: 10e18 as unknown as string,
      },
      {
        stratoRecipient: "0xhex",
        stratoToken: USDC,
        stratoTokenAmount: "0x56bc75e2d63100000",
      },
    ],
    prices,
    parseUsdToWad("5"),
    USDST,
  );

  assert.deepEqual(
    result.eligible.map((d) => d.stratoRecipient),
    ["0xnum"],
  );
  assert.equal(result.skippedBelowMinimum, 1);
});

test("computeVoucherTopUps tops up to cap, skips accounts at/above cap, and deduplicates batch recipients", () => {
  const dep = (r: string) => ({
    stratoRecipient: r,
    stratoToken: USDC,
    stratoTokenAmount: wad(10n),
  });

  const balances = new Map<string, bigint>([
    ["bbbb", 3n * VOUCHER_WAD], // holds 3 -> needs 7
    ["cccc", 10n * VOUCHER_WAD], // at cap -> skip
    ["dddd", 25n * VOUCHER_WAD], // above cap -> skip
  ]);

  const result = computeVoucherTopUps(
    [
      dep("0xAAAA"), // holds 0 -> needs 10
      dep("aaaa"), // duplicate recipient in same batch -> ignored
      dep("0xbbbb"), // holds 3 -> needs 7
      dep("0xcccc"), // at cap -> skip
      dep("0xdddd"), // above cap -> skip
    ],
    balances,
    10,
  );

  assert.deepEqual(result.grants, [
    { to: "0xAAAA", amount: wad(10n) },
    { to: "0xbbbb", amount: wad(7n) },
  ]);
  assert.equal(result.skippedAtCap, 2);
});
