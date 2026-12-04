export const VOUCHER_WAD = 10n ** 18n;
export const DEFAULT_VOUCHER_MINT_COUNT = 10;
export const DEFAULT_VOUCHER_MIN_DEPOSIT_USD = "5";

export interface VoucherDeposit {
  stratoRecipient: string;
  stratoToken: string;
  stratoTokenAmount: string;
}

export interface VoucherEligibilityResult {
  eligible: VoucherDeposit[];
  skippedBelowMinimum: number;
  skippedUnpriced: number;
}

export interface VoucherMintGrant {
  to: string;
  amount: string;
}

export interface VoucherTopUpResult {
  grants: VoucherMintGrant[];
  skippedAtCap: number;
}

export const normalizeHexAddress = (address?: string): string =>
  String(address ?? "").trim().toLowerCase().replace(/^0x/, "");

export const parseVoucherMintCount = (
  raw: string | undefined,
  fallback = DEFAULT_VOUCHER_MINT_COUNT,
): number => {
  if (raw == null || raw.trim() === "") return fallback;
  const trimmed = raw.trim();
  if (!/^\d+$/.test(trimmed)) {
    throw new Error(
      `Invalid VOUCHER_MINT_COUNT "${raw}": expected a non-negative integer`,
    );
  }
  const parsed = Number(trimmed);
  if (!Number.isSafeInteger(parsed)) {
    throw new Error(`Invalid VOUCHER_MINT_COUNT "${raw}": exceeds safe integer range`);
  }
  return parsed;
};

export const parseUsdToWad = (
  raw: string | undefined,
  fallback = DEFAULT_VOUCHER_MIN_DEPOSIT_USD,
): bigint => {
  const trimmed = (raw == null || raw.trim() === "" ? fallback : raw).trim();
  if (!/^\d+(?:\.\d{1,18})?$/.test(trimmed)) {
    throw new Error(
      `Invalid VOUCHER_MIN_DEPOSIT_USD "${raw}": expected a non-negative decimal with at most 18 decimals`,
    );
  }
  const [whole, frac = ""] = trimmed.split(".");
  return BigInt(whole) * VOUCHER_WAD + BigInt(frac.padEnd(18, "0"));
};

export const resolveVoucherConfig = (
  rawMintCount: string | undefined,
  rawMinDepositUsd: string | undefined,
  log: { error: (msg: string) => void; warn: (msg: string) => void } = console,
): { mintCount: number; minDepositUsd: string; minDepositUsdWad: bigint } => {
  let mintCount = DEFAULT_VOUCHER_MINT_COUNT;
  try {
    mintCount = parseVoucherMintCount(rawMintCount, DEFAULT_VOUCHER_MINT_COUNT);
  } catch (error) {
    log.error(
      `[VoucherConfig] ${(error as Error).message}; falling back to default ${DEFAULT_VOUCHER_MINT_COUNT}`,
    );
  }

  let minDepositUsd = DEFAULT_VOUCHER_MIN_DEPOSIT_USD;
  let minDepositUsdWad = parseUsdToWad(DEFAULT_VOUCHER_MIN_DEPOSIT_USD);
  try {
    const trimmed = rawMinDepositUsd?.trim();
    minDepositUsdWad = parseUsdToWad(
      rawMinDepositUsd,
      DEFAULT_VOUCHER_MIN_DEPOSIT_USD,
    );
    minDepositUsd = trimmed || DEFAULT_VOUCHER_MIN_DEPOSIT_USD;
  } catch (error) {
    log.error(
      `[VoucherConfig] ${(error as Error).message}; falling back to default $${DEFAULT_VOUCHER_MIN_DEPOSIT_USD}`,
    );
  }

  if (minDepositUsdWad === 0n) {
    log.warn(
      "[VoucherConfig] VOUCHER_MIN_DEPOSIT_USD is 0; bridge-in voucher economic minimum is disabled",
    );
  }

  return { mintCount, minDepositUsd, minDepositUsdWad };
};

export const filterVoucherEligibleDeposits = (
  deposits: VoucherDeposit[],
  oraclePrices: Map<string, bigint>,
  minDepositUsdWad: bigint,
  usdstAddress: string,
): VoucherEligibilityResult => {
  const normalizedUsdst = normalizeHexAddress(usdstAddress);
  const eligible: VoucherDeposit[] = [];
  let skippedBelowMinimum = 0;
  let skippedUnpriced = 0;

  for (const deposit of deposits) {
    const cleaned = String(deposit.stratoTokenAmount ?? "").trim();
    const amount = /^\d+$/.test(cleaned) ? BigInt(cleaned) : 0n;

    if (amount <= 0n) {
      skippedBelowMinimum += 1;
      continue;
    }

    if (minDepositUsdWad === 0n) {
      eligible.push(deposit);
      continue;
    }

    const tokenKey = normalizeHexAddress(deposit.stratoToken);
    const oraclePrice = oraclePrices.get(tokenKey);
    const priceUsdWad =
      oraclePrice && oraclePrice > 0n
        ? oraclePrice
        : tokenKey === normalizedUsdst
          ? VOUCHER_WAD
          : undefined;

    if (!priceUsdWad) {
      skippedUnpriced += 1;
      continue;
    }

    const depositUsdWad = (amount * priceUsdWad) / VOUCHER_WAD;
    if (depositUsdWad >= minDepositUsdWad) {
      eligible.push(deposit);
    } else {
      skippedBelowMinimum += 1;
    }
  }

  return { eligible, skippedBelowMinimum, skippedUnpriced };
};

export const computeVoucherTopUps = (
  eligibleDeposits: VoucherDeposit[],
  voucherBalances: Map<string, bigint>,
  targetVoucherCount: number,
): VoucherTopUpResult => {
  const targetWad = BigInt(Math.max(0, targetVoucherCount)) * VOUCHER_WAD;
  if (targetWad === 0n || eligibleDeposits.length === 0) {
    return { grants: [], skippedAtCap: 0 };
  }

  const grants: VoucherMintGrant[] = [];
  const seenRecipients = new Set<string>();
  let skippedAtCap = 0;

  for (const deposit of eligibleDeposits) {
    const recipientKey = normalizeHexAddress(deposit.stratoRecipient);
    if (!recipientKey || seenRecipients.has(recipientKey)) {
      continue;
    }
    seenRecipients.add(recipientKey);

    const currentBalance = voucherBalances.get(recipientKey) ?? 0n;
    if (currentBalance >= targetWad) {
      skippedAtCap += 1;
      continue;
    }

    grants.push({
      to: deposit.stratoRecipient,
      amount: (targetWad - currentBalance).toString(),
    });
  }

  return { grants, skippedAtCap };
};
