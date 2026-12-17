import { decodeErrorResult } from "viem";
import { message } from "antd";
import { WAD } from "@/lib/constants";
import { ExternalBridgeStatus, BRIDGE_SCOPES, BRIDGE_NETWORK_NAMES, DEPOSIT_ROUTER_ABI, SUPPORTED_CHAINS, EXTERNAL_BRIDGE_STATUS_LABELS, EXTERNAL_DEPOSIT_REVIEW_STATUS_LABELS, LEGACY_BRIDGE_STATUS_LABELS, UNKNOWN_BRIDGE_STATUS, LEGACY_DEPOSIT_ON_HOLD } from "./constants";
import type { BridgeToken, CompositeRouteQuoteResponse, BridgeTransaction, BridgeReviewItem } from "@strato/shared-types";
import { AutoRouteQuoteBinding, BridgeError, PendingDeposit, WithdrawalPreview } from "./types";
import { ensureHexPrefix } from "@/utils/numberUtils";

export { ExternalBridgeStatus } from "./constants";

export const getBridgeStatusLabel = (status?: string | number, source?: BridgeTransaction["bridgeSource"]) => {
  const labels = source === "legacy" ? LEGACY_BRIDGE_STATUS_LABELS : EXTERNAL_BRIDGE_STATUS_LABELS;
  return labels[Number(status || 0)] || UNKNOWN_BRIDGE_STATUS;
};

export const getDepositStatusLabel = (status?: string | number, source?: BridgeTransaction["bridgeSource"]): { text: string; color: string; description?: string } => {
  if ((source === "external" || (source === "native" && Number(status) !== 0)) && status != null && String(status).trim() !== "") {
    const review = EXTERNAL_DEPOSIT_REVIEW_STATUS_LABELS[Number(status)];
    if (review) return review;
  }
  return getBridgeStatusLabel(status, source);
};

export const getBridgeReviewNextStep = (item: BridgeReviewItem, votePending = false): string => {
  if (item.kind === "withdrawal_cancellation" && !item.refundEvidenceHash) return item.safeProposalHash
    ? "Safe signers — execute the mint-cancellation proposal."
    : "Bridge service — prepare the mint-cancellation proposal.";
  if (item.kind === "withdrawal_refund") {
    if (item.refundStatus === "pending") return "Verifiers — confirm that no external payment occurred.";
    if (item.refundStatus !== "ready") return "Admin — refresh after verifier availability is restored.";
  }
  if (item.approvalStatus === "unavailable") return "Admin — refresh to confirm the current approval state.";
  if (item.approvalStatus === "approved" || item.recoveryStatus === "reopened") {
    return "Bridge service — retry verification and STRATO delivery.";
  }
  if (item.kind === "withdrawal_review" && item.useInstantPath && !item.governance?.cancel_withdrawal?.votesCast && !votePending) {
    return "STRATO admins — vote to cancel this blocked instant withdrawal.";
  }
  if (item.kind === "withdrawal_review" && !item.governance?.cancel_withdrawal?.votesCast && !votePending) return item.safeProposalHash
    ? item.actions.includes("cancel_withdrawal")
      ? "Safe signers — execute the mint proposal, or STRATO admins — request cancellation."
      : "Safe signers — review and execute the mint proposal."
    : "Bridge service — prepare the Safe mint proposal.";
  if (item.recoveryStatus === "refund_pending" && !item.refundEvidenceHash) return item.safeProposalHash
    ? "Safe signers — execute the external refund proposal."
    : "Bridge service — prepare and verify the external refund.";
  if (!item.actions.length) return "Bridge service — continue automated processing.";
  if (votePending) return "STRATO indexing — wait for the submitted governance transaction.";
  if (item.governanceStatus !== "available" || item.actions.some(action => !item.governance?.[action])) {
    return "Admin — refresh after voting status is available.";
  }
  const progress = item.actions.map(action => item.governance![action]!);
  if (progress.some(vote => vote.votesCast >= vote.votesRequired)) {
    return "STRATO admin — execute the decision that reached quorum.";
  }
  if (progress.every(vote => vote.hasVoted)) {
    return "Other STRATO admins — cast the remaining votes.";
  }
  if (item.kind === "withdrawal_refund") return "STRATO admins — vote to return the escrowed tokens.";
  if (item.kind === "withdrawal_cancellation") return "STRATO admins — verify the mint cancellation and vote to refund STRATO escrow.";
  if (item.kind === "withdrawal_review") return "STRATO admins — vote to request permanent mint cancellation.";
  return item.actions.includes("approve")
    ? "STRATO admins — choose verified delivery, refund, or rejection without refund."
    : "STRATO admins — choose refund for a valid burn or rejection when no burn occurred.";
};

/**
 * Normalizes errors from various sources into a consistent BridgeError format
 */
export function normalizeError(error: any, gasSymbol = "ETH"): BridgeError {
  // Handle user rejections first (before other error processing)
  const errorMessage = error?.message || error?.shortMessage || "";
  const errorName = error?.name || "";
  
  if (
    errorMessage.includes("User rejected") ||
    errorMessage.includes("User denied") ||
    errorMessage.includes("denied transaction") ||
    errorName === "UserRejectedRequestError"
  ) {
    return {
      code: "USER_REJECTED",
      message: error.message || errorMessage,
      userMessage: "Transaction cancelled. You can try again when ready.",
    };
  }

  // Checked before the viem branch: viem's shortMessage for this case is a
  // sentence getFriendlyMessage does not recognise.
  if (/insufficient funds|exceeds the balance of the account/i.test(errorMessage)) {
    return {
      code: "GAS_ERROR",
      message: errorMessage,
      userMessage: `Not enough ${gasSymbol} for this transaction and its network fee. Add ${gasSymbol} to your wallet and try again.`,
    };
  }

  // Handle viem errors
  if (error?.shortMessage) {
    return {
      code: error.code,
      reason: error.shortMessage,
      data: error.data,
      message: error.message,
      userMessage: getFriendlyMessage(error.shortMessage, error.data),
    };
  }

  if (error?.response) {
    const data = error.response.data;
    const message = data?.error?.message || data?.error || data?.message;
    return {
      code: "API_ERROR",
      message: typeof message === "string" ? message : errorMessage,
      userMessage: error.response.status < 500 && typeof message === "string"
        ? getFriendlyMessage(message)
        : "Something went wrong. Please try again later.",
    };
  }

  // Handle network-specific errors (not our own "reverted on X network" messages)
  if (/network ?error|failed to fetch|network request failed/i.test(errorMessage)) {
    return {
      code: "NETWORK_ERROR",
      message: error.message,
      userMessage: "Network error. Please check your connection and try again.",
    };
  }

  // Handle contract reverts with custom errors
  if (error?.data) {
    try {
      const decoded = decodeErrorResult({
        abi: DEPOSIT_ROUTER_ABI,
        data: error.data,
      });

      return {
        code: decoded.errorName,
        reason: decoded.errorName,
        data: error.data,
        message: error.message,
        userMessage: getFriendlyMessage(decoded.errorName, error.data),
      };
    } catch {
      // Fall through to generic error handling
    }
  }

  // Generic error handling
  return {
    code: "UNKNOWN_ERROR",
    message: error?.message || "Unknown error occurred",
    userMessage: error?.message || "An unexpected error occurred. Please try again.",
  };
}

export function getQuoteErrorMessage(error: unknown): string {
  const status = (error as { response?: { status?: number } })?.response?.status;
  if (status && status >= 500) return "Quote unavailable. Please try again.";
  const { message } = normalizeError(error);
  if (message === "Automatic routing is not enabled for this bridge route" ||
      message === "Automatic routing is disabled for this native bridge route") {
    return "Routing is not enabled for this token on this network. Choose another token or receive the bridged token directly.";
  }
  if (message.includes("No executable route") || message.includes("No route found")) {
    const rejections = (error as { response?: { data?: { error?: { details?: { rejections?: unknown } } } } })
      ?.response?.data?.error?.details?.rejections;
    if (Array.isArray(rejections)) {
      const reasons = rejections.map((rejection) => {
        switch (rejection?.reason) {
          case "PARTIAL_FILL":
          case "INSUFFICIENT_LIQUIDITY": return "Pool liquidity cannot fill this amount. Try a smaller amount.";
          case "CAPACITY_LIMIT": return "A route deposit or mint limit has been reached. Try a smaller amount or another asset.";
          case "AMOUNT_TOO_SMALL": return "The amount is too small to produce a usable output. Try a larger amount.";
          case "POOL_UNAVAILABLE": return "A required pool is paused or disabled. Try another asset.";
          case "QUOTE_UNAVAILABLE": return "Some route data is unavailable. Please try again.";
          default: return "";
        }
      }).filter(Boolean);
      if (reasons.length) return [...new Set(reasons)].join(" ");
    }
    return getFriendlyMessage(message);
  }
  if (/timeout|timed out/i.test(message)) return "Quote request timed out. Please try again.";
  if (/network error/i.test(message)) return "Unable to fetch a quote. Check your connection and try again.";
  return "Quote unavailable. Please try again.";
}

/**
 * Maps error codes to user-friendly messages
 */
export function getFriendlyMessage(errorName: string, data?: `0x${string}`): string {
  if (errorName.includes("TR: unregistered")) return "The selected pool is not recognized by the trade router. Please contact support.";
  if (errorName.startsWith("Quote expired after approval")) return "Quote expired after approval. Your approval succeeded and is reusable; request a new quote. No deposit was sent.";
  if (errorName.startsWith("Quote expired")) return "Quote expired; request a new quote.";
  if (errorName.includes("No executable route") || errorName.includes("No route found")) return "No route is available for this amount. Try a different amount or token.";
  switch (errorName) {
    case "Trade details changed; review your trade again":
      return "Your trade details or receiving account changed. Review the trade again before submitting.";
    case "Contract wallet cannot receive on STRATO":
      return "This contract wallet cannot receive at the same address on STRATO. Sign in to your STRATO account or connect a key-controlled wallet before depositing.";
    case "Recipient wallet check unavailable":
      return "Unable to verify the receiving wallet. No deposit was sent. Please try again.";
    case "Deposit wallet or session changed":
      return "Your wallet or sign-in session changed. No deposit was sent. Check the receiving account and start again; any completed token approval remains reusable.";
    case "TokenNotAllowed":
      return "This token is not currently supported for bridging.";
    case "BelowMinimum":
      return "Amount is below minimum required. Please try a larger amount.";
    case "NotPermitted":
      return "This token route is not permitted for deposits.";
    case "InvalidAddress":
      return "Invalid address provided. Please check your wallet connection.";
    case "ETHTransferFailed":
      return "ETH transfer failed. Please check your balance and try again.";
    case "insufficient allowance":
      return "Insufficient token allowance. Please approve Permit2 first.";
    case "nonce":
      return "Nonce error. Please try again in a few seconds.";
    case "deadline":
      return "Transaction deadline expired. Please try again.";
    case "USER_REJECTED":
      return "Transaction cancelled by user";
    case "execution reverted":
    case "External bridge transaction reverted":
      return "Transaction reverted. Please check your inputs and try again.";
    case "network error":
      return "Network error. Please check your connection and try again.";
    case "timeout":
      return "Transaction timed out. Please try again.";
    default:
      return "Transaction failed. Please try again or contact support if the issue persists.";
  }
}

/**
 * Formats a transaction hash for display
 */
export function formatTxHash(hash: string): string {
  return `${hash.slice(0, 6)}...${hash.slice(-4)}`;
}

/**
 * Formats a date string for display
 */
export function formatDate(dateString: string): string {
  try {
    const date = new Date(dateString);
    return date.toLocaleString();
  } catch (error) {
    return dateString;
  }
}

export function getWithdrawalExplorerUrl(chainId: string, txHash?: string): string | undefined {
  if (!txHash || !/^(0x)?[0-9a-f]{64}$/i.test(txHash) || /^(0x)?0{64}$/i.test(txHash)) return undefined;
  return getExplorerUrl(chainId, `0x${txHash.replace(/^0x/i, "")}`);
}

/**
 * Creates an explorer URL for a transaction
 */
export function getExplorerUrl(chainId: string, txHash: string): string {
  const chainIdNum = parseInt(chainId);

  switch (chainIdNum) {
    case 1: // Mainnet
      return `https://etherscan.io/tx/${txHash}`;
    case 11155111: // Sepolia
      return `https://sepolia.etherscan.io/tx/${txHash}`;
    case 137: // Polygon
      return `https://polygonscan.com/tx/${txHash}`;
    case 10: // Optimism
      return `https://optimistic.etherscan.io/tx/${txHash}`;
    case 8453: // Base
      return `https://basescan.org/tx/${txHash}`;
    case 84532: // Base Sepolia
      return `https://sepolia.basescan.org/tx/${txHash}`;
    case 59144: // Linea
      return `https://lineascan.build/tx/${txHash}`;
    case 59141: // Linea Sepolia
      return `https://sepolia.lineascan.build/tx/${txHash}`;
    case 42161: // Arbitrum
      return `https://arbiscan.io/tx/${txHash}`;
    case 56: // BSC
      return `https://bscscan.com/tx/${txHash}`;
    case 43114: // Avalanche
      return `https://snowtrace.io/tx/${txHash}`;
    case 4663: // Robinhood Chain
      return `https://robinhoodchain.blockscout.com/tx/${txHash}`;
    case 46630: // Robinhood Chain Testnet
      return `https://explorer.testnet.chain.robinhood.com/tx/${txHash}`;
    case 999: // HyperEVM
      return `https://hyperevmscan.io/tx/${txHash}`;
    default:
      return `https://etherscan.io/tx/${txHash}`;
  }
}

/**
 * Gets chain name from chain ID (supports both number and string)
 */
export function getChainName(chainId: number | string): string {
  const id = Number(chainId);
  return BRIDGE_NETWORK_NAMES[id] ||
    Object.entries(SUPPORTED_CHAINS).find(([, value]) => value === id)?.[0] ||
    "Unknown Chain";
}

/**
 * Bridge status options for filter dropdowns
 */
export const BRIDGE_STATUS_OPTIONS = [
  { value: 0, label: "All Statuses" },
  { value: ExternalBridgeStatus.INITIATED, label: "Initiated" },
  { value: ExternalBridgeStatus.PENDING_REVIEW, label: "Pending Review" },
  { value: ExternalBridgeStatus.READY, label: "Ready" },
  { value: ExternalBridgeStatus.COMPLETED, label: "Completed" },
  { value: ExternalBridgeStatus.CANCELLED, label: "Canceled" },
  { value: ExternalBridgeStatus.REFUNDED, label: "Refunded" },
  { value: ExternalBridgeStatus.ABORTED, label: "Aborted" },
];

export const DEPOSIT_STATUS_OPTIONS = BRIDGE_STATUS_OPTIONS.filter(({ value }) =>
  [0, ExternalBridgeStatus.INITIATED, ExternalBridgeStatus.PENDING_REVIEW, ExternalBridgeStatus.COMPLETED, ExternalBridgeStatus.ABORTED].includes(value)
).map(option => ({ ...option, label: option.value === ExternalBridgeStatus.ABORTED ? "Rejected / Aborted" : option.label })).concat([
  { value: ExternalBridgeStatus.REJECTED_NO_FUNDS, label: "Rejected — no funds received" },
  { value: ExternalBridgeStatus.REFUND_PENDING, label: "Refund processing" },
  { value: ExternalBridgeStatus.REFUNDED, label: "Refunded" },
]);

export const LEGACY_DEPOSIT_STATUS_OPTIONS = [
  ...DEPOSIT_STATUS_OPTIONS.filter(option => ![6, 8, 9].includes(option.value)).map(option => ({ ...option, label: option.value === 2 ? "Pending" : option.value === ExternalBridgeStatus.ABORTED ? "Aborted" : option.label })),
  { value: LEGACY_DEPOSIT_ON_HOLD, label: "On Hold" },
];

export const WITHDRAWAL_STATUS_LABELS: Record<number, string> = {
  [ExternalBridgeStatus.CANCELLATION_PENDING]: "Cancelation pending",
  [ExternalBridgeStatus.INITIATED]: "Requested",
  [ExternalBridgeStatus.PENDING_REVIEW]: "Pending Review",
  [ExternalBridgeStatus.READY]: "Processing",
  [ExternalBridgeStatus.COMPLETED]: "Completed",
  [ExternalBridgeStatus.CANCELLED]: "Canceled",
  [ExternalBridgeStatus.REFUNDED]: "Refunded",
  [ExternalBridgeStatus.ABORTED]: "Canceled",
};

// CANCELLED is reserved; the bridge contracts use ABORTED for cancellations.
export const WITHDRAWAL_STATUS_OPTIONS = BRIDGE_STATUS_OPTIONS
  .filter(({ value }) => value !== ExternalBridgeStatus.CANCELLED)
  .map(({ value, label }) => ({ value, label: WITHDRAWAL_STATUS_LABELS[value] ?? label }))
  .concat([{ value: ExternalBridgeStatus.CANCELLATION_PENDING, label: "Cancelation pending" }]);

/**
 * Chain options for filter dropdowns
 */
export const CHAIN_OPTIONS = [
  { value: null, label: "All Chains" },
  ...Object.entries(SUPPORTED_CHAINS).map(([name, id]) => ({
    value: id,
    label: BRIDGE_NETWORK_NAMES[id] || name,
  })),
];

/**
 * Handles copying text to clipboard with user feedback
 */
export const handleCopyToClipboard = async (text: string): Promise<void> => {
  try {
    await navigator.clipboard.writeText(text);
    message.success("Copied to clipboard");
  } catch (error) {
    message.error("Failed to copy");
  }
};

const readPendingDeposits = (): PendingDeposit[] => JSON.parse(localStorage.getItem(BRIDGE_SCOPES.fund.pendingDepositsKey) || '[]');

export function addPendingDeposit(entry: PendingDeposit): void {
  localStorage.setItem(BRIDGE_SCOPES.fund.pendingDepositsKey, JSON.stringify([...readPendingDeposits(), entry]));
}

export function removePendingDeposit(txHash: string): void {
  localStorage.setItem(BRIDGE_SCOPES.fund.pendingDepositsKey, JSON.stringify(readPendingDeposits().filter((p) => p?.externalTxHash !== txHash)));
}

/** A deposit of the same token to the same recipient sent in the last 10 minutes and not yet seen by the API. */
export function findRecentPendingDeposit(stratoRecipient: string, stratoToken: string, externalChainId: string): PendingDeposit | undefined {
  const recipient = ensureHexPrefix(stratoRecipient)?.toLowerCase();
  const token = ensureHexPrefix(stratoToken)?.toLowerCase();
  return readPendingDeposits().find((p) =>
    String(p?.externalChainId) === externalChainId &&
    ensureHexPrefix(p?.DepositInfo?.stratoRecipient)?.toLowerCase() === recipient &&
    ensureHexPrefix(p?.DepositInfo?.stratoToken)?.toLowerCase() === token &&
    Date.now() - Date.parse(p?.block_timestamp) < 10 * 60 * 1000
  );
}

export function mergePendingDeposits(apiDeposits: any[], userAddress: string | null, storageKey: string = BRIDGE_SCOPES.fund.pendingDepositsKey): {
  remaining: any[];
} {
  // Move pending Trade-New submissions recorded before the storage split.
  const fundPending = JSON.parse(localStorage.getItem(BRIDGE_SCOPES.fund.pendingDepositsKey) || '[]');
  const isTradeDeposit = (deposit: any) => !!deposit.depositRouter || deposit.routeType === "native" || deposit.type === "route";
  const tradePending = fundPending.filter(isTradeDeposit);
  if (tradePending.length) {
    const existing = JSON.parse(localStorage.getItem(BRIDGE_SCOPES.trade.pendingDepositsKey) || '[]');
    const known = new Set(existing.map((deposit: any) => `${deposit.externalChainId}:${deposit.externalTxHash}`));
    localStorage.setItem(BRIDGE_SCOPES.trade.pendingDepositsKey, JSON.stringify([
      ...existing, ...tradePending.filter((deposit: any) => !known.has(`${deposit.externalChainId}:${deposit.externalTxHash}`)),
    ]));
    localStorage.setItem(BRIDGE_SCOPES.fund.pendingDepositsKey, JSON.stringify(fundPending.filter((deposit: any) => !isTradeDeposit(deposit))));
  }
  const pendingRaw = JSON.parse(localStorage.getItem(storageKey) || '[]');
  const apiTxHashes = new Set(apiDeposits.map((tx: any) => tx?.externalTxHash));
  const user = ensureHexPrefix(userAddress)?.toLowerCase();
  const isOwn = (p: any) => !!user && ensureHexPrefix(p?.DepositInfo?.stratoRecipient)?.toLowerCase() === user;
  const kept = pendingRaw.filter((p: any) => !(isOwn(p) && apiTxHashes.has(p?.externalTxHash)));
  localStorage.setItem(storageKey, JSON.stringify(kept));
  return { remaining: kept.filter(isOwn) };
}

export function assertAutoRouteQuote(
  quote: CompositeRouteQuoteResponse,
  binding: AutoRouteQuoteBinding,
  now = Math.floor(Date.now() / 1000),
): void {
  const address = (value: string) => {
    const normalized = value.replace(/^0x/i, "").toLowerCase();
    if (!/^[0-9a-f]{40}$/.test(normalized)) throw new Error("Invalid quote token address");
    return normalized;
  };
  if (!Number.isSafeInteger(quote.deadline) || quote.deadline <= now) throw new Error("Quote expired; request a new quote");
  if (binding.routeType && quote.bridge.routeType !== binding.routeType) throw new Error("Quote bridge type changed");
  if (binding.routeType === "native" && (!binding.externalBridge || !quote.bridge.externalBridge ||
      BigInt(`0x${address(binding.externalBridge)}`) === 0n ||
      address(binding.externalBridge) !== address(quote.bridge.externalBridge) ||
      BigInt(quote.bridge.bridgedAmount) !== binding.externalAmount)) {
    throw new Error("Invalid native redemption quote");
  }
  if (BigInt(quote.bridge.externalChainId) !== BigInt(binding.externalChainId) ||
      address(quote.bridge.externalToken) !== address(binding.externalToken) ||
      address(quote.bridge.targetStratoToken) !== address(binding.targetStratoToken) ||
      address(quote.tokenIn) !== address(binding.targetStratoToken) ||
      address(quote.tokenOut) !== address(binding.tokenOut) ||
      address(quote.depositAction.actionToken) !== address(binding.tokenOut)) throw new Error("Quote does not match the selected route and output token");
  if (binding.externalAmount <= 0n || BigInt(quote.bridge.externalAmount) !== binding.externalAmount ||
      Number(quote.bridge.externalDecimals) !== binding.externalDecimals ||
      BigInt(quote.amountIn) !== BigInt(quote.bridge.bridgedAmount) || BigInt(quote.amountIn) <= 0n) throw new Error("Quote does not match the deposit amount");
  if (!Number.isInteger(binding.slippageBps) || binding.slippageBps < 1 || binding.slippageBps >= 10000 ||
      quote.slippageBps !== binding.slippageBps) throw new Error("Quote slippage does not match");
  const minimum = BigInt(quote.depositAction.minFinalOut);
  const output = BigInt(quote.amountOut);
  if (minimum <= 0n || minimum !== BigInt(quote.minFinalOut) || minimum > output ||
      minimum < output * BigInt(10000 - binding.slippageBps) / 10000n) throw new Error("Invalid quote minimum output");
  const plain = address(binding.targetStratoToken) === address(binding.tokenOut);
  if (quote.depositAction.action !== (plain ? 0 : 4) || (plain && (quote.steps.length !== 0 || output !== BigInt(quote.amountIn) || minimum !== output))) {
    throw new Error("Quote action does not match the selected output token");
  }
}

export function isWithdrawalRouteAvailable(route: BridgeToken): boolean {
  return route.enabled && (route.routeType === "native"
    ? !!route.externalBridge && !route.withdrawalsPaused && !route.withdrawalsDisabled
    : route.withdrawalsEnabled === true);
}

export function getWithdrawalPreview(route: BridgeToken, amount: bigint): WithdrawalPreview {
  if (!isWithdrawalRouteAvailable(route)) throw new Error("Withdrawals are unavailable for this asset.");
  if (amount <= 0n) throw new Error("Enter an amount greater than zero.");
  const native = route.routeType === "native";
  let externalAmount = amount, escrowAmount = amount;
  if (!native) {
    const decimals = Number(route.externalDecimals);
    if (!/^\d+$/.test(String(route.externalDecimals)) || !Number.isInteger(decimals) || decimals < 0 || decimals > 18) {
      throw new Error("External token decimals are unavailable.");
    }
    const scale = 10n ** BigInt(18 - decimals);
    if (route.rebaseRequired) {
      const factor = BigInt(route.rebaseFactor || "0");
      if (factor <= 0n) throw new Error("The asset conversion rate is unavailable. Try again shortly.");
      const scaledWad = scale * WAD;
      externalAmount = amount * factor / scaledWad;
      escrowAmount = (externalAmount * scaledWad + factor - 1n) / factor;
    } else {
      externalAmount = amount / scale;
      escrowAmount = externalAmount * scale;
    }
  }
  if (externalAmount <= 0n) throw new Error("Amount is below the external token's minimum unit.");
  const cap = BigInt(route.maxPerWithdrawal || "0");
  if (cap > 0n && (native ? amount : externalAmount) > cap) throw new Error("Amount exceeds the per-withdrawal limit.");
  if ((native ? amount : externalAmount) < BigInt(route.minPerWithdrawal || "0")) throw new Error("Amount is below the minimum withdrawal.");
  if (native && BigInt(route.maxOutstandingWithdrawal || "0") > 0n && amount > BigInt(route.remainingOutstandingWithdrawal || "0")) {
    throw new Error("Amount exceeds the remaining bridge capacity.");
  }
  const threshold = BigInt((native ? route.instantWithdrawalThreshold : route.manualReviewThreshold) || "0");
  return {
    externalAmount: externalAmount.toString(), escrowAmount: escrowAmount.toString(),
    manualReview: native ? threshold === 0n || amount > threshold : threshold > 0n && externalAmount > threshold,
  };
}
