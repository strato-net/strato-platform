import {
  config,
  getChainRpcUrl,
  getNativeRepresentationBridgeAddress,
} from "../config";
import { JsonRpcProvider } from "ethers";
import { execute, executeGoverned } from "../utils/stratoHelper";
import sendEmail from "./emailService";
import { NonEmptyArray, WithdrawalInfo, NativeWithdrawalInfo, NativeDepositArgs, ConfirmDepositArgs, ConfirmNativeDepositArgs, SafeTransactionData } from "../types";
import {
  createSafeTransactions,
  findWithdrawalPayouts,
  getSafeOnChainNonce,
  proposeSafeTransactions,
  WithdrawalPayout,
} from "./safeService";
import { groupByChain } from "../utils/safeHelper";
import { withdrawalProposalJournal } from "./withdrawalProposalJournal";
import { logInfo, logError } from "../utils/logger";
import { mintVouchersForDeposits } from "./voucherService";
import { eth } from "../utils/api";
import {
  buildNativeMintRequest,
  executeNativeMint,
  getExistingNativeMintTxHash,
  getNativeMintOnChainState,
  getNativeMintProposalExecution,
  proposeNativeMint,
} from "./nativeMintService";

let cachedStratoNetworkId: bigint | null = null;
const announcedManualNativeWithdrawals = new Map<string, string | null>();
const pendingNativeInstantWithdrawalTxHashes = new Map<string, string>();
const inFlightSafeProposalWithdrawals = new Set<string>();

const normalizeOptionalHash = (value?: string | null): string | null => {
  const normalized = value?.trim();
  if (!normalized) return null;
  const withoutPrefix = normalized.replace(/^0x/i, "");
  return /^0+$/.test(withoutPrefix) ? null : normalized;
};

const getStratoNetworkId = async (): Promise<bigint> => {
  if (cachedStratoNetworkId != null) {
    return cachedStratoNetworkId;
  }

  const metadata: any = await eth.get("/metadata");
  const networkId = metadata?.networkID;
  if (networkId == null) {
    throw new Error("Network ID not found in STRATO metadata");
  }

  cachedStratoNetworkId = BigInt(networkId.toString());
  return cachedStratoNetworkId;
};

const getNativeMintRequest = async (
  withdrawal: NativeWithdrawalInfo,
  sourceChainId: bigint,
) => {
  const bridgeAddress = getNativeRepresentationBridgeAddress(
    Number(withdrawal.externalChainId),
  );
  if (!bridgeAddress) {
    throw new Error(
      `CHAIN_${Number(withdrawal.externalChainId)}_NATIVE_REPRESENTATION_BRIDGE_ADDRESS is not configured`,
    );
  }
  return buildNativeMintRequest(
    withdrawal,
    sourceChainId,
    config.nativeBridge.address!,
    bridgeAddress,
  );
};

const submitNativeMint = async (
  withdrawal: NativeWithdrawalInfo,
  sourceChainId: bigint,
): Promise<string> => {
  const payload = await getNativeMintRequest(withdrawal, sourceChainId);
  return executeNativeMint(payload);
};

const getDestinationChainLatestTimestamp = async (
  externalChainId: string | number,
): Promise<bigint | null> => {
  const provider = new JsonRpcProvider(getChainRpcUrl(BigInt(externalChainId)));
  const latestBlock = await provider.getBlock("latest");
  return latestBlock ? BigInt(latestBlock.timestamp) : null;
};

const isDestinationMintReady = async (
  withdrawal: NativeWithdrawalInfo,
): Promise<boolean> => {
  const notBefore = BigInt(withdrawal.nativeMintNotBefore || 0);
  if (notBefore <= 0n) {
    return true;
  }

  const latestTimestamp = await getDestinationChainLatestTimestamp(
    withdrawal.externalChainId,
  );
  if (latestTimestamp == null || latestTimestamp >= notBefore) {
    return true;
  }

  logInfo(
    "BridgeService",
    `Native withdrawal ${withdrawal.withdrawalId} destination chain is not ready for mint; latest block timestamp ${latestTimestamp.toString()} is before notBefore ${notBefore.toString()}`,
  );
  return false;
};

const findExistingNativeMint = async (
  withdrawal: NativeWithdrawalInfo,
  sourceChainId: bigint,
): Promise<string | null> => {
  const payload = await getNativeMintRequest(withdrawal, sourceChainId);
  return getExistingNativeMintTxHash(payload);
};

const proposeManualNativeMint = async (
  withdrawal: NativeWithdrawalInfo,
  sourceChainId: bigint,
): Promise<string> => {
  const payload = await getNativeMintRequest(withdrawal, sourceChainId);
  return proposeNativeMint(payload);
};

const syncManualNativeMintProposal = async (
  withdrawal: NativeWithdrawalInfo,
  proposalReference: string | null,
): Promise<boolean> => {
  if (!proposalReference) {
    return false;
  }

  const result = await getNativeMintProposalExecution(
    proposalReference,
    withdrawal.externalChainId,
  );

  if (result.status === "pending") {
    return true;
  }

  if (result.status === "rejected") {
    const sourceChainId = await getStratoNetworkId();
    const request = await getNativeMintRequest(withdrawal, sourceChainId);
    const mintState = await getNativeMintOnChainState(request);
    if (mintState.processed) {
      const existingTxHash = await getExistingNativeMintTxHash(request);
      if (existingTxHash) {
        await execute({
          contractName: "StratoNativeBridge",
          contractAddress: config.nativeBridge.address!,
          method: "finalizeWithdrawal",
          args: {
            id: Number(withdrawal.withdrawalId),
            externalTxHash: existingTxHash,
            nativeMintProposalHash: proposalReference,
          },
        });
        announcedManualNativeWithdrawals.delete(withdrawal.withdrawalId);
      } else {
        logError("BridgeService", new Error(`Native mint ${mintState.mintId} already processed on L1; refusing auto-abort`), {
          operation: "syncManualNativeMintProposal",
          withdrawalId: withdrawal.withdrawalId,
        });
      }
      return true;
    }
    if (!mintState.cancelled && !mintState.expired) {
      logInfo("BridgeService", `Holding native withdrawal ${withdrawal.withdrawalId} in PENDING_REVIEW: attestation ${mintState.mintId} is still valid on L1 (cancelMint or wait for expiry before aborting)`);
      return true;
    }

    await execute({
      contractName: "StratoNativeBridge",
      contractAddress: config.nativeBridge.address!,
      method: "abortWithdrawal",
      args: {
        id: Number(withdrawal.withdrawalId),
      },
    });
    announcedManualNativeWithdrawals.delete(withdrawal.withdrawalId);
    return true;
  }

  if (!result.txHash) {
    return true;
  }

  await execute({
    contractName: "StratoNativeBridge",
    contractAddress: config.nativeBridge.address!,
    method: "finalizeWithdrawal",
    args: {
      id: Number(withdrawal.withdrawalId),
      externalTxHash: result.txHash,
      nativeMintProposalHash: proposalReference,
    },
  });
  announcedManualNativeWithdrawals.delete(withdrawal.withdrawalId);
  return true;
};

const recordNativeWithdrawalProposal = async (
  withdrawalId: string,
  proposalReference: string,
) => {
  await execute({
    contractName: "StratoNativeBridge",
    contractAddress: config.nativeBridge.address!,
    method: "recordWithdrawalProposal",
    args: {
      id: Number(withdrawalId),
      nativeMintProposalHash: proposalReference,
    },
  });
};

export const recordNativeDepositBatch = async (
  depositArgs: NonEmptyArray<NativeDepositArgs>
) => {
  if (!config.nativeBridge.address) {
    throw new Error("Native bridge address not configured");
  }

  try {
    await execute(
      depositArgs.map((deposit) => ({
        contractName: "StratoNativeBridge",
        contractAddress: config.nativeBridge.address!,
        method: "recordDeposit",
        args: {
          externalChainId: deposit.externalChainId,
          externalBridge: deposit.externalBridge,
          externalRedemptionId: deposit.externalRedemptionId,
          externalSender: deposit.externalSender,
          externalTxHash: deposit.externalTxHash,
          representationToken: deposit.representationToken,
          stratoRecipient: deposit.stratoRecipient,
          stratoTokenAmount: deposit.stratoTokenAmount,
        },
      }))
    );

    logInfo(
      "BridgeService",
      `Successfully recorded ${depositArgs.length} native deposits`,
    );
  } catch (error) {
    const errorMessage = (error as Error).message;

    if (
      errorMessage.includes("SNB: duplicate deposit")
    ) {
      logInfo(
        "BridgeService",
        `Native deposits already processed by another server: ${depositArgs.length} deposits (${depositArgs.map((d) => `${d.externalBridge}:${d.externalRedemptionId}`).join(", ")})`,
      );
      return;
    }

    throw error;
  }
};

export const confirmDepositBatch = async (deposits: NonEmptyArray<ConfirmDepositArgs>) => {
  const externalChainIds = deposits.map((deposit) => deposit.externalChainId);
  const externalTxHashes = deposits.map((deposit) => deposit.externalTxHash);

  try {
    await executeGoverned({
      contractName: "MercataBridge",
      contractAddress: config.bridge.address!,
      method: "confirmDepositBatch",
      args: {
        externalChainIds,
        externalTxHashes,
      },
    });

    logInfo(
      "BridgeService",
      `Successfully confirmed ${deposits.length} deposits`,
    );

    await mintVouchersForDeposits(deposits);
  } catch (error) {
    const errorMessage = (error as Error).message;
    
    // Check if this is a bad state error (expected when multiple servers confirm same deposits)
    if (errorMessage.includes("MB: bad state")) {
      logInfo(
        "BridgeService",
        `Deposits already confirmed by another server: ${deposits.length} deposits (${externalTxHashes.join(", ")})`,
      );
      return; // Gracefully handle already confirmed deposits
    }
    
    // Re-throw other errors
    throw error;
  }
};

export const confirmNativeDepositBatch = async (
  deposits: NonEmptyArray<ConfirmNativeDepositArgs>
) => {
  if (!config.nativeBridge.address) {
    throw new Error("Native bridge address not configured");
  }

  const depositIds = deposits.map((deposit) => deposit.depositId);

  try {
    await execute(
      deposits.map((deposit) => ({
        contractName: "StratoNativeBridge",
        contractAddress: config.nativeBridge.address!,
        method: "confirmDeposit",
        args: {
          externalChainId: deposit.externalChainId,
          externalBridge: deposit.externalBridge,
          externalRedemptionId: deposit.externalRedemptionId,
        },
      }))
    );

    logInfo(
      "BridgeService",
      `Successfully confirmed ${deposits.length} native deposits`,
    );

    await mintVouchersForDeposits(deposits);
  } catch (error) {
    const errorMessage = (error as Error).message;

    if (errorMessage.includes("SNB: bad state")) {
      logInfo(
        "BridgeService",
        `Native deposits already confirmed by another server: ${deposits.length} deposits (${depositIds.join(", ")})`,
      );
      return;
    }

    throw error;
  }
};

export const reviewDepositBatch = async (deposits: NonEmptyArray<ConfirmDepositArgs>) => {
  const externalChainIds = deposits.map((deposit) => deposit.externalChainId);
  const externalTxHashes = deposits.map((deposit) => deposit.externalTxHash);

  try {
    await executeGoverned({
      contractName: "MercataBridge",
      contractAddress: config.bridge.address!,
      method: "reviewDepositBatch",
      args: {
        externalChainIds,
        externalTxHashes,
      },
    });

    logInfo(
      "BridgeService",
      `Successfully set ${deposits.length} deposits to pending review`,
    );
  } catch (error) {
    const errorMessage = (error as Error).message;
    
    // Check if this is a bad state error (expected when multiple servers review same deposits)
    if (errorMessage.includes("MB: bad state")) {
      logInfo(
        "BridgeService",
        `Deposits already reviewed by another server: ${deposits.length} deposits (${externalTxHashes.join(", ")})`,
      );
      return; // Gracefully handle already reviewed deposits
    }
    
    // Re-throw other errors
    throw error;
  }
};

export const reviewNativeDepositBatch = async (
  deposits: NonEmptyArray<ConfirmNativeDepositArgs>
) => {
  if (!config.nativeBridge.address) {
    throw new Error("Native bridge address not configured");
  }

  const depositIds = deposits.map((deposit) => deposit.depositId);

  try {
    await execute(
      deposits.map((deposit) => ({
        contractName: "StratoNativeBridge",
        contractAddress: config.nativeBridge.address!,
        method: "reviewDeposit",
        args: {
          externalChainId: deposit.externalChainId,
          externalBridge: deposit.externalBridge,
          externalRedemptionId: deposit.externalRedemptionId,
        },
      }))
    );

    logInfo(
      "BridgeService",
      `Successfully set ${deposits.length} native deposits to pending review`,
    );
  } catch (error) {
    const errorMessage = (error as Error).message;

    if (errorMessage.includes("SNB: bad state")) {
      logInfo(
        "BridgeService",
        `Native deposits already reviewed by another server: ${deposits.length} deposits (${depositIds.join(", ")})`,
      );
      return;
    }

    throw error;
  }
};

export const confirmWithdrawalBatch = async (
  withdrawals: NonEmptyArray<WithdrawalInfo>,
) => {
  const eligibleWithdrawals = withdrawals.filter((withdrawal) => {
    const withdrawalId = String(withdrawal.withdrawalId);
    if (inFlightSafeProposalWithdrawals.has(withdrawalId)) {
      logInfo(
        "BridgeService",
        `Skipping withdrawal ${withdrawalId}; Safe proposal is already in progress`,
      );
      return false;
    }
    inFlightSafeProposalWithdrawals.add(withdrawalId);
    return true;
  });

  if (eligibleWithdrawals.length === 0) return;

  try {
    await confirmEligibleWithdrawalBatch(
      eligibleWithdrawals as NonEmptyArray<WithdrawalInfo>,
    );
  } finally {
    for (const withdrawal of eligibleWithdrawals) {
      inFlightSafeProposalWithdrawals.delete(String(withdrawal.withdrawalId));
    }
  }
};

const payoutSafes = () => [config.safe.address, config.safe.hotWalletAddress];

// Payouts the Safes already hold for these withdrawals, looked up on each withdrawal's own chain
const findExistingPayouts = async (
  withdrawals: WithdrawalInfo[],
): Promise<Map<string, WithdrawalPayout[]>> => {
  const existing = new Map<string, WithdrawalPayout[]>();
  for (const [chainId, chainWithdrawals] of groupByChain(withdrawals)) {
    const payouts = await findWithdrawalPayouts(chainId, payoutSafes());
    for (const withdrawal of chainWithdrawals) {
      const found = payouts.get(String(withdrawal.withdrawalId));
      if (found?.length) existing.set(String(withdrawal.withdrawalId), found);
    }
  }
  return existing;
};

/**
 * A withdrawal still INITIATED on STRATO whose payout is already in a Safe is never given a
 * second payout. With exactly one payout, record that one on STRATO; with more, a human must
 * reject the extras first.
 */
const adoptExistingPayouts = async (existing: Map<string, WithdrawalPayout[]>) => {
  for (const [withdrawalId, payouts] of existing) {
    const hashes = payouts.map((payout) => payout.safeTxHash);
    if (payouts.length > 1) {
      logError(
        "BridgeService",
        new Error(
          `Withdrawal ${withdrawalId} has ${payouts.length} payouts in the Safe (${hashes.join(", ")}); reject all but one before it can proceed`,
        ),
      );
      continue;
    }

    logInfo(
      "BridgeService",
      `Withdrawal ${withdrawalId} already has Safe payout ${hashes[0]}; recording it instead of proposing another`,
    );
    try {
      await executeGoverned({
        contractName: "MercataBridge",
        contractAddress: config.bridge.address!,
        method: "confirmWithdrawalBatch",
        args: { ids: [withdrawalId], custodyTxHashes: hashes },
      });
    } catch (error) {
      // Usually Cirrus had not caught up with a confirmation that already landed
      if ((error as Error).message.includes("MB: bad state")) continue;
      throw error;
    }
    logError(
      "BridgeService",
      new Error(
        `Withdrawal ${withdrawalId} had Safe payout ${hashes[0]} without a STRATO confirmation; it is now recorded`,
      ),
    );
  }
};

const confirmEligibleWithdrawalBatch = async (
  withdrawals: NonEmptyArray<WithdrawalInfo>,
) => {
  const existing = await findExistingPayouts(withdrawals);
  await adoptExistingPayouts(existing);
  const unpaid = withdrawals.filter((w) => !existing.has(String(w.withdrawalId)));
  if (unpaid.length === 0) return;

  const transactionProposals = await createSafeTransactions(unpaid as NonEmptyArray<WithdrawalInfo>);
  if (!transactionProposals || transactionProposals.length === 0) return;

  // Proposals come back grouped by chain, so pair ids and hashes from the proposals themselves
  const withdrawalIds = transactionProposals.map((tx) => tx.withdrawalId);
  const custodyTxHashes = transactionProposals.map((tx) => tx.safeTxHash);

  // Keep the signed payouts before STRATO can point at them: if the confirmation lands but
  // proposing fails, the withdrawal-tx poller proposes exactly this transaction later
  await withdrawalProposalJournal.record(
    transactionProposals.map((proposal) => ({
      withdrawalId: proposal.withdrawalId,
      proposal,
    })),
  );

  try {
    logInfo("BridgeService", "Confirming non-native withdrawals on STRATO", {
      withdrawalIds,
      custodyTxHashes,
    });
    // Resolves only on success; a pending or failed confirmation throws before any payout is proposed
    await executeGoverned({
      contractName: "MercataBridge",
      contractAddress: config.bridge.address!,
      method: "confirmWithdrawalBatch",
      args: {
        ids: withdrawalIds,
        custodyTxHashes,
      },
    });
  } catch (executeError) {
    const errorMessage = (executeError as Error).message;
    if (errorMessage.includes("MB: bad state")) {
      logInfo(
        "BridgeService",
        `Withdrawals already confirmed: ${withdrawalIds.join(", ")}; only the custody tx recorded on STRATO will be proposed`,
      );
      return;
    }
    throw executeError;
  }

  const proposed = new Set(
    await proposeSafeTransactions(transactionProposals as NonEmptyArray<SafeTransactionData>),
  );
  await withdrawalProposalJournal.markProposed([...proposed]);

  const emailPromises = transactionProposals
    .filter((proposal) => proposed.has(proposal.safeTxHash))
    .map(async (proposal) => {
      try {
        await sendEmail(proposal.safeTxHash, proposal.externalChainId);
        return "success";
      } catch (emailError) {
        logError("BridgeService", emailError as Error, {
          operation: "sendEmail",
          safeTxHash: proposal.safeTxHash,
        });
        return "failed";
      }
    });

  const emailResults = await Promise.all(emailPromises);
  const successCount = emailResults.filter((r) => r === "success").length;
  const failureCount = emailResults.filter((r) => r === "failed").length;
  logInfo(
    "BridgeService",
    `Email notifications: ${successCount} sent, ${failureCount} failed for batch of ${withdrawals.length} withdrawals`,
  );
};

/**
 * Propose custody transactions that STRATO recorded but the Safe service never received,
 * using the relayer's saved copy. Returns the withdrawals whose saved transaction can never
 * execute because its Safe nonce was used by something else; those must be aborted.
 */
export const proposeRecordedCustodyTxs = async (
  withdrawals: Array<{ id: Number; safeTxHash: string }>,
  externalChainId: number,
): Promise<Number[]> => {
  const unexecutable: Number[] = [];
  const toPropose: SafeTransactionData[] = [];
  const onChainNonces = new Map<string, number>();
  const existingPayouts = await findWithdrawalPayouts(externalChainId, payoutSafes());

  for (const { id, safeTxHash } of withdrawals) {
    const entry = await withdrawalProposalJournal.get(safeTxHash);
    if (!entry) {
      logError(
        "BridgeService",
        new Error(
          `Withdrawal ${id} points at Safe transaction ${safeTxHash}, which the Safe service does not have and this relayer has no copy of; resolve it manually`,
        ),
      );
      continue;
    }

    // Neither propose nor abort while the Safe holds any payout for this withdrawal
    const existing = existingPayouts.get(String(id)) ?? [];
    if (existing.length > 0) {
      logError(
        "BridgeService",
        new Error(
          `Withdrawal ${id} records custody tx ${safeTxHash}, but the Safe holds payout(s) ${existing.map((p) => p.safeTxHash).join(", ")} for it; resolve it manually`,
        ),
      );
      continue;
    }

    const { safeAddress, nonce } = entry.proposal;
    if (!onChainNonces.has(safeAddress)) {
      onChainNonces.set(safeAddress, await getSafeOnChainNonce(externalChainId, safeAddress));
    }
    // It was never proposed, so nobody else could have signed or executed it: a used nonce
    // means another transaction took the slot and this payout can never happen
    if (nonce < onChainNonces.get(safeAddress)!) {
      logInfo(
        "BridgeService",
        `Withdrawal ${id} custody tx ${safeTxHash} was never proposed and Safe nonce ${nonce} is already used; aborting so the escrow is refunded`,
      );
      unexecutable.push(id);
      continue;
    }
    logInfo(
      "BridgeService",
      `Withdrawal ${id} custody tx ${safeTxHash} was recorded on STRATO but never proposed; proposing the saved transaction`,
    );
    toPropose.push(entry.proposal);
  }

  if (toPropose.length > 0) {
    const proposed = await proposeSafeTransactions(toPropose as NonEmptyArray<SafeTransactionData>);
    await withdrawalProposalJournal.markProposed(proposed);
  }
  return unexecutable;
};

export const finaliseWithdrawalBatch = async (
  ids: NonEmptyArray<Number>,
) => {
  try {
    await executeGoverned({
      contractName: "MercataBridge",
      contractAddress: config.bridge.address!,
      method: "finaliseWithdrawalBatch",
      args: {
        ids,
      },
    });

    logInfo(
      "BridgeService",
      `Successfully finalized ${ids.length} withdrawals`,
    );
  } catch (error) {
    const errorMessage = (error as Error).message;
    
    // Check if this is a bad state error (expected when multiple servers finalize same withdrawals)
    if (errorMessage.includes("MB: bad state")) {
      logInfo(
        "BridgeService",
        `Withdrawals already finalized by another server: ${ids.length} withdrawals (${ids.join(", ")})`,
      );
      return; // Gracefully handle already finalized withdrawals
    }
    
    // Re-throw other errors
    throw error;
  }
};

export const handleRejectedWithdrawalBatch = async (
  ids: NonEmptyArray<Number>,
) => {

  try {
    await execute({
      contractName: "MercataBridge",
      contractAddress: config.bridge.address!,
      method: "abortWithdrawalBatch",
      args: {
        ids,
      },
    });

    logInfo(
      "BridgeService",
      `Successfully aborted ${ids.length} rejected withdrawals`,
    );
  } catch (error) {
    const errorMessage = (error as Error).message;
    
    // Check if this is a not abortable error (expected when multiple servers abort same withdrawals)
    if (errorMessage.includes("MB: not abortable")) {
      logInfo(
        "BridgeService",
        `Withdrawals already aborted by another server: ${ids.length} withdrawals (${ids.join(", ")})`,
      );
      return; // Gracefully handle already aborted withdrawals
    }
    
    // Re-throw other errors
    throw error;
  }
};

const ensureNativeWithdrawalPending = async (
  withdrawal: NativeWithdrawalInfo,
): Promise<boolean> => {
  if (String(withdrawal.bridgeStatus) === "2") {
    return true;
  }

  await execute({
    contractName: "StratoNativeBridge",
    contractAddress: config.nativeBridge.address!,
    method: "markWithdrawalPending",
    args: {
      id: Number(withdrawal.withdrawalId),
    },
  });
  return false;
};

const getNativeInstantWithdrawalDelayRemaining = (
  withdrawal: NativeWithdrawalInfo,
): number => {
  const notBefore = BigInt(withdrawal.nativeMintNotBefore || 0);
  if (notBefore <= 0n) {
    return 0;
  }

  const now = BigInt(Math.floor(Date.now() / 1000));
  return notBefore > now ? Number(notBefore - now) : 0;
};

export const finalizeNativeWithdrawalBatch = async (
  withdrawals: NonEmptyArray<NativeWithdrawalInfo>,
) => {
  if (!config.nativeBridge.address) {
    throw new Error("Native bridge address not configured");
  }

  const sourceChainId = await getStratoNetworkId();
  const failures: Array<{ withdrawalId: string; message: string }> = [];
  let successful = 0;

  for (const withdrawal of withdrawals) {
    if (!withdrawal.useInstantPath) {
      failures.push({
        withdrawalId: withdrawal.withdrawalId,
        message: "native withdrawal is not instant-eligible",
      });
      continue;
    }

    try {
      const alreadyPending = await ensureNativeWithdrawalPending(withdrawal);
      if (!alreadyPending) {
        logInfo(
          "BridgeService",
          `Native instant withdrawal ${withdrawal.withdrawalId} moved to pending review`,
        );
        continue;
      }

      const delayRemaining = getNativeInstantWithdrawalDelayRemaining(withdrawal);
      if (delayRemaining > 0) {
        logInfo(
          "BridgeService",
          `Native instant withdrawal ${withdrawal.withdrawalId} is pending review for ${delayRemaining}s before destination mint`,
        );
        continue;
      }

      if (!(await isDestinationMintReady(withdrawal))) {
        continue;
      }

      let externalTxHash =
        pendingNativeInstantWithdrawalTxHashes.get(withdrawal.withdrawalId) ||
        await findExistingNativeMint(withdrawal, sourceChainId);
      if (!externalTxHash) {
        externalTxHash = await submitNativeMint(withdrawal, sourceChainId);
      }
      pendingNativeInstantWithdrawalTxHashes.set(
        withdrawal.withdrawalId,
        externalTxHash,
      );

      // A pending finalize throws; the mint hash stays cached so the retry reuses it
      await execute({
        contractName: "StratoNativeBridge",
        contractAddress: config.nativeBridge.address!,
        method: "finalizeWithdrawal",
        args: {
          id: Number(withdrawal.withdrawalId),
          externalTxHash,
          nativeMintProposalHash: "",
        },
      });

      pendingNativeInstantWithdrawalTxHashes.delete(withdrawal.withdrawalId);
      successful += 1;
    } catch (error) {
      const errorMessage = (error as Error).message;

      if (
        errorMessage.includes("SNB: bad state") ||
        errorMessage.includes("SNB: tx hash already set")
      ) {
        pendingNativeInstantWithdrawalTxHashes.delete(withdrawal.withdrawalId);
        logInfo(
          "BridgeService",
          `Native withdrawal already finalized by another server: ${withdrawal.withdrawalId}`,
        );
        continue;
      }

      failures.push({
        withdrawalId: withdrawal.withdrawalId,
        message: errorMessage,
      });
      logError("BridgeService", error as Error, {
        operation: "finalizeNativeWithdrawalBatch",
        withdrawalId: withdrawal.withdrawalId,
        externalChainId: withdrawal.externalChainId,
      });
    }
  }

  if (successful > 0) {
    logInfo(
      "BridgeService",
      `Successfully finalized ${successful} native withdrawals`,
    );
  }

  if (failures.length > 0) {
    throw new Error(
      `Failed to finalize ${failures.length} native withdrawals: ${failures
        .map((failure) => `${failure.withdrawalId} (${failure.message})`)
        .join(", ")}`,
    );
  }
};

export const queueManualNativeWithdrawalBatch = async (
  withdrawals: NonEmptyArray<NativeWithdrawalInfo>,
) => {
  if (!config.nativeBridge.address) {
    throw new Error("Native bridge address not configured");
  }

  const sourceChainId = await getStratoNetworkId();

  for (const withdrawal of withdrawals) {
    if (withdrawal.useInstantPath) {
      continue;
    }

    const recordedProposalReference = normalizeOptionalHash(
      withdrawal.nativeMintProposalHash,
    );
    const existingProposalReference =
      recordedProposalReference ||
      normalizeOptionalHash(
        announcedManualNativeWithdrawals.get(withdrawal.withdrawalId),
      );

    if (existingProposalReference) {
      try {
        if (!recordedProposalReference) {
          await recordNativeWithdrawalProposal(
            withdrawal.withdrawalId,
            existingProposalReference,
          );
        }
        await syncManualNativeMintProposal(
          withdrawal,
          existingProposalReference,
        );
      } catch (error) {
        const errorMessage = (error as Error).message;
        if (
          errorMessage.includes("SNB: bad state") ||
          errorMessage.includes("SNB: tx hash already set")
        ) {
          announcedManualNativeWithdrawals.delete(withdrawal.withdrawalId);
          continue;
        }
        logError("BridgeService", error as Error, {
          operation: "syncManualNativeMintProposal",
          withdrawalId: withdrawal.withdrawalId,
          externalChainId: withdrawal.externalChainId,
        });
      }
      continue;
    }

    try {
      const alreadyPending = await ensureNativeWithdrawalPending(withdrawal);
      if (!alreadyPending) {
        logInfo(
          "BridgeService",
          `Native withdrawal ${withdrawal.withdrawalId} moved to pending review before manual proposal`,
        );
        continue;
      }
      const proposalReference = await proposeManualNativeMint(
        withdrawal,
        sourceChainId,
      );
      announcedManualNativeWithdrawals.set(
        withdrawal.withdrawalId,
        proposalReference,
      );
      await recordNativeWithdrawalProposal(withdrawal.withdrawalId, proposalReference);

      try {
        await sendEmail(proposalReference, withdrawal.externalChainId);
      } catch (emailError) {
        logError("BridgeService", emailError as Error, {
          operation: "sendEmail",
          safeTxHash: proposalReference,
          withdrawalId: withdrawal.withdrawalId,
        });
      }

      const baseMessage =
        `Native withdrawal ${withdrawal.withdrawalId} exceeds the instant threshold and remains pending manual approval/execution`;
      const suffix = proposalReference
        ? ` (reference: ${proposalReference})`
        : "";
      logInfo("BridgeService", `${baseMessage}${suffix}`);
    } catch (error) {
      logError("BridgeService", error as Error, {
        operation: "queueManualNativeWithdrawalBatch",
        withdrawalId: withdrawal.withdrawalId,
        externalChainId: withdrawal.externalChainId,
      });
    }
  }
};
