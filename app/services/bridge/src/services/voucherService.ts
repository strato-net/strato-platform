import { config } from "../config";
import { executeGoverned } from "../utils/stratoHelper";
import { logInfo, logError } from "../utils/logger";
import { getOraclePrices, getVoucherBalances } from "./cirrusService";
import {
  computeVoucherTopUps,
  filterVoucherEligibleDeposits,
  normalizeHexAddress,
  VoucherDeposit,
} from "./voucherPolicy";

export const mintVouchersForDeposits = async (deposits: VoucherDeposit[]) => {
  const voucherContractAddress = config.voucher.contractAddress;
  const voucherCount = config.voucher.mintCount;
  const minDepositUsdWad = config.voucher.minDepositUsdWad;

  if (voucherCount <= 0 || deposits.length === 0) {
    return;
  }

  let oraclePrices = new Map<string, bigint>();
  if (minDepositUsdWad > 0n) {
    const tokensToPrice = deposits
      .map((d) => normalizeHexAddress(d.stratoToken))
      .filter(Boolean);

    if (tokensToPrice.length > 0) {
      try {
        oraclePrices = await getOraclePrices(tokensToPrice);
      } catch (error) {
        logError("VoucherService", error as Error, {
          operation: "getOraclePrices",
          depositCount: deposits.length,
        });
        return;
      }
    }
  }

  const { eligible, skippedBelowMinimum, skippedUnpriced } =
    filterVoucherEligibleDeposits(
      deposits,
      oraclePrices,
      minDepositUsdWad,
      config.usdst.address,
    );

  if (skippedBelowMinimum > 0 || skippedUnpriced > 0) {
    logInfo(
      "VoucherService",
      `Voucher eligibility: ${eligible.length}/${deposits.length} eligible (min $${config.voucher.minDepositUsd}, skippedBelowMinimum=${skippedBelowMinimum}, skippedUnpriced=${skippedUnpriced})`,
    );
  }

  if (eligible.length === 0) {
    return;
  }

  let voucherBalances: Map<string, bigint>;
  try {
    voucherBalances = await getVoucherBalances(
      eligible.map((d) => d.stratoRecipient),
    );
  } catch (error) {
    logError("VoucherService", error as Error, {
      operation: "getVoucherBalances",
      eligibleCount: eligible.length,
    });
    return;
  }

  const { grants, skippedAtCap } = computeVoucherTopUps(
    eligible,
    voucherBalances,
    voucherCount,
  );

  if (skippedAtCap > 0) {
    logInfo(
      "VoucherService",
      `Voucher top-up cap (${voucherCount}): ${grants.length} recipient(s) to top up, ${skippedAtCap} already at or above cap`,
    );
  }

  if (grants.length === 0) {
    return;
  }

  logInfo(
    "VoucherService",
    `Topping up vouchers (cap ${voucherCount}) for ${grants.length} eligible recipient(s)`,
  );

  try {
    const mintTransactions = grants.map(({ to, amount }) => ({
      contractName: "Voucher",
      contractAddress: voucherContractAddress,
      method: "mint",
      args: { to, amount },
    }));

    const result = await executeGoverned(mintTransactions);
    logInfo(
      "VoucherService",
      `Successfully topped up vouchers (cap ${voucherCount}) for ${grants.length} user(s), tx: ${result.hash}`,
    );
  } catch (error) {
    logError("VoucherService", error as Error, {
      grantCount: grants.length,
    });
  }
};
