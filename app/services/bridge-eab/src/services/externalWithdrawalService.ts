import { verifierAuthorizationHeader } from "../utils/verifierAccessToken";
import { toSafeTransactionData, withSafeProposalQueue } from "./safeProposalService";
import { promises as fs } from "fs";
import path from "path";
import { randomUUID } from "crypto";
import { getChainProvider, getFinalizedBlockNumber } from "./rpcService";
import {
  AbiCoder,
  Contract,
  Interface,
  JsonRpcProvider,
  MaxUint256,
  Signature,
  TypedDataEncoder,
  keccak256,
  verifyTypedData,
} from "ethers";
import { OperationType } from "@safe-global/types-kit";
import axios from "axios";
import { verifierIssues } from "../utils/processingIssues";
import {
  config,
  VERIFIER_REQUEST_TIMEOUT_MS,
  SAFE_PENDING_SCAN_LIMIT,
  EXTERNAL_BRIDGE_LOG_BLOCK_RANGE,
  getDepositConfirmationPolicy,
  getExternalBridgeExecutorKmsConfig,
  getExternalBridgeVerifierUrls,
} from "../config";
import { PersistedWithdrawalReview, WithdrawalInfo, ProcessingIssue } from "../types";
import { ensureHexPrefix, safeChecksum } from "../utils/utils";
import { fetch as http, retry } from "../utils/api";
import { DigestKmsSigner } from "../utils/kmsSigner";
import { logError } from "../utils/logger";

export interface WithdrawalAuthorization {
  sourceChainId: string;
  sourceBridge: string;
  sourceWithdrawalId: string;
  destinationChainId: string;
  destinationVault: string;
  token: string;
  recipient: string;
  amount: string;
  notBefore: string;
  deadline: string;
  signerSetVersion: string;
}

export interface WithdrawalReview {
  sourceChainId: string;
  sourceBridge: string;
  sourceWithdrawalId: string;
  destinationChainId: string;
  destinationVault: string;
  token: string;
  recipient: string;
  amount: string;
}

const EXTERNAL_VAULT_ABI = [
  "function withdrawalCapacity(address token,uint256 amount) view returns (uint256 available,uint256 retryAfterSeconds)",
  "function availableLiquidity(address token) view returns (uint256)",
  "function attestationThreshold() view returns (uint8)",
  "function attestationSigners(address signer) view returns (bool)",
  "function maxAuthorizationValiditySeconds() view returns (uint256)",
  "function signerSetVersion() view returns (uint256)",
  "function approveLargeWithdrawal(bytes32 reviewDigest,uint256 approvalDeadline)",
  "function reservations(bytes32) view returns (uint8 status,address token,address recipient,uint256 amount,uint256 deadline,bytes32 authorizationDigest)",
  "function reserve((uint256 sourceChainId,address sourceBridge,uint256 sourceWithdrawalId,uint256 destinationChainId,address destinationVault,address token,address recipient,uint256 amount,uint256 notBefore,uint256 deadline,uint256 signerSetVersion) authorization,bytes[] signatures) returns (bytes32)",
  "function release(bytes32 reservationId)",
  "function cancelExpired(bytes32 reservationId)",
  "event WithdrawalReserved(bytes32 indexed reservationId,bytes32 indexed authorizationDigest,uint256 indexed sourceWithdrawalId,address token,address recipient,uint256 amount,uint256 deadline)",
  "event WithdrawalReleased(bytes32 indexed reservationId,address indexed token,address indexed recipient,uint256 amount)",
  "event WithdrawalCancelled(bytes32 indexed reservationId)",
];

const WITHDRAWAL_AUTHORIZATION_TYPES = {
  WithdrawalAuthorization: [
    { name: "sourceChainId", type: "uint256" },
    { name: "sourceBridge", type: "address" },
    { name: "sourceWithdrawalId", type: "uint256" },
    { name: "destinationChainId", type: "uint256" },
    { name: "destinationVault", type: "address" },
    { name: "token", type: "address" },
    { name: "recipient", type: "address" },
    { name: "amount", type: "uint256" },
    { name: "notBefore", type: "uint256" },
    { name: "deadline", type: "uint256" },
    { name: "signerSetVersion", type: "uint256" },
  ],
};

const WITHDRAWAL_REVIEW_TYPES = {
  WithdrawalReview: WITHDRAWAL_AUTHORIZATION_TYPES.WithdrawalAuthorization.slice(
    0,
    8,
  ),
};

const vaultInterface = new Interface(EXTERNAL_VAULT_ABI);
const pendingReviewProposals = new Map<string, ReturnType<typeof createWithdrawalReviewProposal>>();

export const getPendingWithdrawalReview = async (review: WithdrawalReview): Promise<string | undefined> => {
  const digest = getWithdrawalReviewDigest(review);
  const safeAddress = config.safe.address || "";
  const journalPath = path.join(process.cwd(), "data", "safe-reviews", `${review.destinationChainId}-${safeAddress.toLowerCase()}-${digest}.json`);
  let saved: PersistedWithdrawalReview;
  try { saved = JSON.parse(await fs.readFile(journalPath, "utf8")); }
  catch (error: any) { if (error.code === "ENOENT") return; throw error; }
  if (saved.reviewDigest !== digest || saved.proposal?.safeAddress !== safeAddress ||
      !/^\d+$/.test(saved.approvalDeadline) || !/^0x[0-9a-f]{64}$/i.test(saved.proposal.safeTxHash)) {
    throw new Error("Invalid persisted Safe review proposal");
  }
  if (BigInt(saved.approvalDeadline) > BigInt(Math.floor(Date.now() / 1000))) return saved.proposal.safeTxHash;
};

const authorizationDomain = (authorization: WithdrawalAuthorization) => ({
  name: "ExternalBridgeVault",
  version: "1",
  chainId: BigInt(authorization.destinationChainId),
  verifyingContract: authorization.destinationVault,
});

const reviewDomain = (review: WithdrawalReview) => ({
  name: "ExternalBridgeVault",
  version: "1",
  chainId: BigInt(review.destinationChainId),
  verifyingContract: review.destinationVault,
});

export const buildWithdrawalReview = (
  withdrawal: WithdrawalInfo,
  sourceChainId: bigint,
  sourceBridgeAddress: string,
): WithdrawalReview => {
  if (!withdrawal.vault) {
    throw new Error(`Withdrawal ${withdrawal.withdrawalId} is missing its vault`);
  }
  return {
    sourceChainId: sourceChainId.toString(),
    sourceBridge: safeChecksum(sourceBridgeAddress),
    sourceWithdrawalId: withdrawal.withdrawalId,
    destinationChainId: withdrawal.externalChainId.toString(),
    destinationVault: safeChecksum(withdrawal.vault),
    token: safeChecksum(withdrawal.externalToken),
    recipient: safeChecksum(withdrawal.externalRecipient),
    amount: withdrawal.externalTokenAmount,
  };
};

export const getWithdrawalReviewDigest = (review: WithdrawalReview): string =>
  TypedDataEncoder.hash(
    reviewDomain(review),
    WITHDRAWAL_REVIEW_TYPES,
    review,
  );

export const getExternalChainLatestTimestamp = async (
  chainId: string | number,
): Promise<bigint> => {
  const provider = getChainProvider(BigInt(chainId));
  const latestBlock = await provider.getBlock("latest");
  if (!latestBlock) {
    throw new Error(`Latest block not found for chain ${chainId}`);
  }
  return BigInt(latestBlock.timestamp);
};

const createWithdrawalReviewProposal = async (
  review: WithdrawalReview,
): Promise<{
  reviewDigest: string;
  approvalDeadline: string;
  proposalHash: string;
}> => {
  const chainId = Number(review.destinationChainId);
  if (!Number.isSafeInteger(chainId) || chainId <= 0) {
    throw new Error(
      `Unsupported external review chain id: ${review.destinationChainId}`,
    );
  }
  const provider = getChainProvider(chainId);
  const latestBlock = await provider.getBlock("latest");
  if (!latestBlock) {
    throw new Error(`Latest block not found for chain ${chainId}`);
  }
  const approvalDeadline =
    BigInt(latestBlock.timestamp) +
    BigInt(config.externalAssetBridge.manualReviewValiditySeconds);
  const reviewDigest = getWithdrawalReviewDigest(review);
  const safeAddress = config.safe.address || "";
  const relayer = config.safe.safeProposerAddress || "";
  return withSafeProposalQueue(chainId, `review:${reviewDigest}`, async ({ protocolKit, apiKit }) => {
  const journalPath = path.join(process.cwd(), "data", "safe-reviews", `${chainId}-${safeAddress.toLowerCase()}-${reviewDigest}.json`);
  let saved: PersistedWithdrawalReview | undefined;
  try {
    saved = JSON.parse(await fs.readFile(journalPath, "utf8"));
  } catch (error: any) {
    if (error.code !== "ENOENT") throw error;
  }
  if (saved) {
    if (saved.reviewDigest !== reviewDigest || saved.proposal?.safeAddress !== safeAddress ||
        !/^\d+$/.test(saved.approvalDeadline) || !/^0x[0-9a-f]{64}$/i.test(saved.proposal.safeTxHash)) {
      throw new Error("Invalid persisted Safe review proposal");
    }
    if (BigInt(saved.approvalDeadline) > BigInt(latestBlock.timestamp)) {
      try {
        await apiKit.getTransaction(saved.proposal.safeTxHash);
        return { reviewDigest, approvalDeadline: saved.approvalDeadline, proposalHash: saved.proposal.safeTxHash };
      } catch (error: any) {
        if (error.statusCode !== 404 && error.status !== 404 && error.response?.status !== 404) throw error;
        const savedNonce = Number(saved.proposal.safeTransactionData?.nonce);
        const currentNonce = Number(await protocolKit.getNonce());
        if (!Number.isSafeInteger(savedNonce) || savedNonce < 0 ||
            !Number.isSafeInteger(currentNonce) || currentNonce < 0) {
          throw new Error("Invalid persisted or current Safe nonce");
        }
        if (currentNonce <= savedNonce) {
          await apiKit.proposeTransaction(saved.proposal);
          return { reviewDigest, approvalDeadline: saved.approvalDeadline, proposalHash: saved.proposal.safeTxHash };
        }
      }
    }
  }
  if (!saved) {
    // The journal can be lost, and a READY withdrawal has no review hash on STRATO: reuse a matching proposal still in the Safe queue.
    const { results } = await apiKit.getPendingTransactions(safeAddress, { limit: SAFE_PENDING_SCAN_LIMIT });
    for (const tx of results) {
      const data = toSafeTransactionData(tx);
      let digest: string, deadline: bigint;
      try { [digest, deadline] = vaultInterface.decodeFunctionData("approveLargeWithdrawal", data.data); } catch { continue; }
      if (data.to.toLowerCase() !== review.destinationVault.toLowerCase() || String(data.value) !== "0" ||
          Number(data.operation) !== OperationType.Call || digest.toLowerCase() !== reviewDigest.toLowerCase() ||
          BigInt(deadline) <= BigInt(latestBlock.timestamp) ||
          (await protocolKit.getTransactionHash({ data } as any)).toLowerCase() !== tx.safeTxHash.toLowerCase()) continue;
      return { reviewDigest, approvalDeadline: String(deadline), proposalHash: tx.safeTxHash };
    }
  }
  let nonce = Number(
    await retry(() => apiKit.getNextNonce(safeAddress), {
      logPrefix: "ExternalWithdrawalService",
    }),
  );
  // Journals reserve nonces even when the Safe service has not indexed a proposal yet.
  const journalDirectory = path.dirname(journalPath);
  await fs.mkdir(journalDirectory, { recursive: true });
  const prefix = `${chainId}-${safeAddress.toLowerCase()}-`;
  for (const name of await fs.readdir(journalDirectory)) {
    if (!name.startsWith(prefix) || !name.endsWith(".json")) continue;
    const entry = JSON.parse(await fs.readFile(path.join(journalDirectory, name), "utf8")) as PersistedWithdrawalReview;
    const reservedNonce = Number(entry.proposal?.safeTransactionData?.nonce);
    if (entry.proposal?.safeAddress !== safeAddress || !Number.isSafeInteger(reservedNonce) || reservedNonce < 0) {
      throw new Error("Invalid persisted Safe review nonce; restore the journal before proposing");
    }
    nonce = Math.max(nonce, reservedNonce + 1);
  }
  if (!Number.isSafeInteger(nonce) || nonce < 0) throw new Error("Invalid Safe nonce");
  const safeTransaction = await protocolKit.createTransaction({
    transactions: [{
      to: review.destinationVault,
      value: "0",
      data: vaultInterface.encodeFunctionData("approveLargeWithdrawal", [
        reviewDigest,
        approvalDeadline,
      ]),
      operation: OperationType.Call,
    }],
    options: { nonce },
  });
  const proposalHash = await protocolKit.getTransactionHash(safeTransaction);
  const signature = await protocolKit.signHash(proposalHash);
  const proposal = {
    safeAddress,
    safeTransactionData: safeTransaction.data,
    safeTxHash: proposalHash,
    senderAddress: relayer,
    senderSignature: signature.data,
  };
  const temporaryPath = `${journalPath}.${randomUUID()}.tmp`;
  const file = await fs.open(temporaryPath, "wx", 0o600);
  try {
    await file.writeFile(JSON.stringify({ reviewDigest, approvalDeadline: approvalDeadline.toString(), proposal }));
    await file.sync();
  } finally { await file.close(); }
  await fs.rename(temporaryPath, journalPath);
  const directory = await fs.open(path.dirname(journalPath), "r");
  try { await directory.sync(); } finally { await directory.close(); }
  await retry(() => apiKit.proposeTransaction(proposal), { logPrefix: "ExternalWithdrawalService" });

  return {
    reviewDigest,
    approvalDeadline: approvalDeadline.toString(),
    proposalHash,
  };
  });
};

export const proposeWithdrawalReview = (review: WithdrawalReview) => {
  const key = `${config.safe.address}:${getWithdrawalReviewDigest(review)}`;
  const existing = pendingReviewProposals.get(key);
  if (existing) return existing;
  const pending = createWithdrawalReviewProposal(review).finally(() => {
    pendingReviewProposals.delete(key);
  });
  pendingReviewProposals.set(key, pending);
  return pending;
};

export class WithdrawalManualReviewError extends Error {}

// Pre-flight: ask every verifier for its policy decision before
// markWithdrawalReady starts the authorization clock. A demanded manual
// review surfaces as WithdrawalManualReviewError so the caller can record the
// review on STRATO while the withdrawal is still INITIATED; any other failure
// (verifier down, reject) blocks processing until the next poll, because a
// withdrawal marked READY cannot re-enter review.
export const checkWithdrawalPolicy = async (
  authorization: WithdrawalAuthorization,
): Promise<void> => {
  const signerUrls = getExternalBridgeVerifierUrls(
    BigInt(authorization.destinationChainId),
  );
  if (signerUrls.length === 0) {
    throw new Error(
      `CHAIN_${authorization.destinationChainId}_EXTERNAL_BRIDGE_VERIFIER_URLS is not configured`,
    );
  }
  const results = await Promise.allSettled(
    signerUrls.map(async (url) =>
      axios.post(`${url}/v1/check-withdrawal`, authorization, {
        maxRedirects: 0,
        timeout: VERIFIER_REQUEST_TIMEOUT_MS,
        signal: AbortSignal.timeout(VERIFIER_REQUEST_TIMEOUT_MS),
        headers: await verifierAuthorizationHeader(url, authorization.destinationChainId),
      }),
    ),
  );
  const issues = results.flatMap((result, index) => result.status === "rejected" ? verifierIssues(result.reason, index) : []);
  if (
    results.some(
      (result) =>
        result.status === "rejected" &&
        axios.isAxiosError(result.reason) &&
        result.reason.response?.status === 409 &&
        result.reason.response?.data?.decision === "manual_review",
    )
  ) {
    throw Object.assign(new WithdrawalManualReviewError(
      `Local verifier manual review required for withdrawal ${authorization.sourceWithdrawalId}`,
    ), { issues });
  }
  const failure = results.find((result) => result.status === "rejected");
  if (failure && failure.status === "rejected") throw Object.assign(failure.reason, { issues });
};

export const signWithdrawalAuthorization = async (
  authorization: WithdrawalAuthorization,
  onFailures?: (issues: ProcessingIssue[]) => void,
): Promise<string[]> => {
  const signerUrls = getExternalBridgeVerifierUrls(
    BigInt(authorization.destinationChainId),
  );
  if (signerUrls.length === 0) {
    throw new Error(
      `CHAIN_${authorization.destinationChainId}_EXTERNAL_BRIDGE_VERIFIER_URLS is not configured`,
    );
  }
  const provider = getChainProvider(BigInt(authorization.destinationChainId));
  const vault = new Contract(
    safeChecksum(authorization.destinationVault),
    EXTERNAL_VAULT_ABI,
    provider,
  );
  const threshold = Number(await vault.attestationThreshold());
  if (
    !Number.isSafeInteger(threshold) ||
    threshold < 2 ||
    threshold > signerUrls.length
  ) {
    throw new Error("Invalid external withdrawal verifier configuration");
  }

  const results = await Promise.allSettled(
    signerUrls.map(async (url) => {
      const response = await axios.post(
        `${url}/v1/sign-withdrawal`,
        authorization,
        {
          maxRedirects: 0,
          timeout: VERIFIER_REQUEST_TIMEOUT_MS,
          signal: AbortSignal.timeout(VERIFIER_REQUEST_TIMEOUT_MS),
          headers: await verifierAuthorizationHeader(url, authorization.destinationChainId),
        },
      );
      const signature = Signature.from(response.data.signature).serialized;
      const recovered = verifyTypedData(
        authorizationDomain(authorization),
        WITHDRAWAL_AUTHORIZATION_TYPES,
        authorization,
        signature,
      ).toLowerCase();
      if (
        typeof response.data.authorizationSigner !== "string" ||
        recovered !== response.data.authorizationSigner.toLowerCase()
      ) {
        throw new Error(`Signer ${url} returned an invalid signature`);
      }
      if (!(await vault.attestationSigners(recovered))) {
        throw new Error(`Signer ${url} is not registered on the destination vault`);
      }
      return {
        signer: recovered,
        signature,
      };
    }),
  );

  const signatures = new Map<string, string>();
  const manualReviewRequired = results.filter(
    (result) =>
      result.status === "rejected" &&
      axios.isAxiosError(result.reason) &&
      result.reason.response?.status === 409 &&
      result.reason.response?.data?.decision === "manual_review",
  ).length;
  const issues = results.flatMap((result, index) => result.status === "rejected" ? verifierIssues(result.reason, index) : []);
  onFailures?.(issues);
  for (const result of results) {
    if (result.status !== "fulfilled") continue;
    const response = result.value;
    if (signatures.has(response.signer)) {
      logError(
        "ExternalWithdrawal",
        new Error(`Duplicate external bridge signer ${response.signer}`),
        {
          operation: "signWithdrawalAuthorization",
          withdrawalId: authorization.sourceWithdrawalId,
        },
      );
      continue;
    }
    signatures.set(response.signer, response.signature);
  }
  const sorted = [...signatures.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .slice(0, threshold)
    .map(([, signature]) => signature);
  if (manualReviewRequired > 0) {
    await proposeWithdrawalReview(authorization);
    throw Object.assign(new Error(
      `Local verifier manual review requires executed Safe approval for withdrawal ${authorization.sourceWithdrawalId}`,
    ), { issues });
  }
  if (sorted.length < threshold) {
    throw Object.assign(new Error(
      `External withdrawal verifier quorum unavailable: received ${sorted.length}, require ${threshold}`,
    ), { issues });
  }
  return sorted;
};

export const getWithdrawalCapacity = async (withdrawal: WithdrawalInfo) => {
  if (!withdrawal.vault) throw new Error(`Withdrawal ${withdrawal.withdrawalId} is missing its vault`);
  const provider = getChainProvider(BigInt(withdrawal.externalChainId));
  const vault = new Contract(safeChecksum(withdrawal.vault), EXTERNAL_VAULT_ABI, provider);
  const token = safeChecksum(withdrawal.externalToken);
  const [capacity, liquidity] = await Promise.all([
    vault.withdrawalCapacity(token, withdrawal.externalTokenAmount),
    vault.availableLiquidity(token),
  ]);
  // withdrawalCapacity only checks the rate-limit bucket; reserve additionally
  // requires availableLiquidity (vault balance minus reservations). A withdrawal
  // marked READY without liquidity cannot be reserved, cannot be aborted by the
  // user, and expires into a governance refund, so cap the reported capacity by
  // liquidity here. This is a snapshot, not a reservation: a concurrent
  // reservation can still consume liquidity before reserve(), where the
  // retry-until-deadline and refund paths remain the backstop. Liquidity
  // refills only when deposits arrive, so a shortfall has no retry schedule.
  const bucket = BigInt(capacity.available);
  return {
    available: BigInt(liquidity) < bucket ? BigInt(liquidity) : bucket,
    retryAfterSeconds: BigInt(withdrawal.externalTokenAmount) > BigInt(liquidity)
      ? MaxUint256 : BigInt(capacity.retryAfterSeconds),
  };
};

export const buildWithdrawalAuthorization = async (
  withdrawal: WithdrawalInfo,
  sourceChainId: bigint,
  sourceBridgeAddress: string,
): Promise<WithdrawalAuthorization> => {
  if (!withdrawal.vault) {
    throw new Error(`Withdrawal ${withdrawal.withdrawalId} is missing its vault`);
  }

  const destinationChainId = BigInt(withdrawal.externalChainId);
  const provider = getChainProvider(destinationChainId);
  const vault = new Contract(
    safeChecksum(withdrawal.vault),
    EXTERNAL_VAULT_ABI,
    provider,
  );
  const [latestBlock, validity, signerSetVersion] = await Promise.all([
    provider.getBlock("latest"),
    vault.maxAuthorizationValiditySeconds(),
    vault.signerSetVersion(),
  ]);
  if (!latestBlock) {
    throw new Error(`Latest block not found for chain ${destinationChainId}`);
  }

  const validitySeconds = BigInt(validity.toString());
  const storedDeadline = BigInt(withdrawal.authorizationDeadline || 0);
  const hasStoredAuthorization = storedDeadline > 0n;
  if (
    hasStoredAuthorization &&
    (withdrawal.authorizationNotBefore == null ||
      BigInt(withdrawal.signerSetVersion || 0) <= 0n)
  ) {
    throw new Error(
      `Withdrawal ${withdrawal.withdrawalId} has incomplete authorization state`,
    );
  }
  const notBefore = hasStoredAuthorization
    ? BigInt(withdrawal.authorizationNotBefore!)
    : BigInt(latestBlock.timestamp);
  // A reviewed withdrawal cannot be marked ready or reserved past its Safe approval, so a late approval gets the
  // time that is left instead of a deadline STRATO and the vault would refuse.
  const approvalDeadline = String(withdrawal.bridgeStatus) === "2" ? BigInt(withdrawal.reviewApprovalDeadline || 0) : 0n;
  const deadline = hasStoredAuthorization
    ? storedDeadline
    : approvalDeadline > 0n && approvalDeadline < notBefore + validitySeconds
      ? approvalDeadline
      : notBefore + validitySeconds;
  if (validitySeconds <= 0n) {
    throw new Error(`Vault on chain ${destinationChainId} has invalid validity`);
  }

  return {
    sourceChainId: sourceChainId.toString(),
    sourceBridge: safeChecksum(sourceBridgeAddress),
    sourceWithdrawalId: withdrawal.withdrawalId,
    destinationChainId: destinationChainId.toString(),
    destinationVault: safeChecksum(withdrawal.vault),
    token: safeChecksum(withdrawal.externalToken),
    recipient: safeChecksum(withdrawal.externalRecipient),
    amount: withdrawal.externalTokenAmount,
    notBefore: notBefore.toString(),
    deadline: deadline.toString(),
    signerSetVersion:
      withdrawal.signerSetVersion || signerSetVersion.toString(),
  };
};

export const getReservationId = (
  authorization: WithdrawalAuthorization,
): string =>
  keccak256(
    AbiCoder.defaultAbiCoder().encode(
      ["uint256", "address", "uint256"],
      [
        authorization.sourceChainId,
        authorization.sourceBridge,
        authorization.sourceWithdrawalId,
      ],
    ),
  );

export const getEventTransactionHash = async (
  provider: JsonRpcProvider,
  vaultAddress: string,
  eventName:
    | "WithdrawalReserved"
    | "WithdrawalReleased"
    | "WithdrawalCancelled"
    | "DepositRefunded"
    | "RedemptionRefunded"
    | "NativeMintCanceled",
  reservationId: string,
  notBefore: string,
  eventInterface: Interface = vaultInterface,
): Promise<string> => {
  const latest = await provider.getBlock("latest");
  if (!latest) throw new Error("Latest block unavailable for bridge recovery");
  let lower = 0;
  let upper = latest.number;
  while (lower < upper) {
    const middle = Math.floor((lower + upper) / 2);
    const block = await provider.getBlock(middle);
    if (!block) throw new Error(`Block ${middle} unavailable for bridge recovery`);
    if (BigInt(block.timestamp) < BigInt(notBefore)) lower = middle + 1;
    else upper = middle;
  }
  let toBlock = latest.number;
  let range = EXTERNAL_BRIDGE_LOG_BLOCK_RANGE;
  while (toBlock >= lower) {
    const fromBlock = Math.max(lower, toBlock - range + 1);
    let logs;
    try {
      logs = await provider.getLogs({
        address: vaultAddress,
        topics: eventInterface.encodeFilterTopics(eventName, [reservationId]),
        fromBlock,
        toBlock,
      });
    } catch (error) {
      if (range === 1) throw error;
      range = Math.max(1, Math.floor(range / 2));
      continue;
    }
    const transactionHash = logs.at(-1)?.transactionHash;
    if (transactionHash) return transactionHash;
    toBlock = fromBlock - 1;
  }
  throw new Error(`${eventName} event not found for ${reservationId}`);
};

export const getReservationState = async (
  authorization: WithdrawalAuthorization,
  includeReservationTxHash = true,
): Promise<{
  reservationId: string;
  status: number;
  latestTimestamp: bigint;
  signerSetVersion: bigint;
  reservationTxHash?: string;
}> => {
  const provider = getChainProvider(BigInt(authorization.destinationChainId));
  const vault = new Contract(
    authorization.destinationVault,
    EXTERNAL_VAULT_ABI,
    provider,
  );
  const reservationId = getReservationId(authorization);
  const [reservation, latestBlock, signerSetVersion] = await Promise.all([
    vault.reservations(reservationId),
    provider.getBlock("latest"),
    vault.signerSetVersion(),
  ]);
  if (!latestBlock) {
    throw new Error(
      `Latest block not found for chain ${authorization.destinationChainId}`,
    );
  }
  const status = Number(reservation.status ?? reservation[0]);
  return {
    reservationId,
    status,
    latestTimestamp: BigInt(latestBlock.timestamp),
    signerSetVersion: BigInt(signerSetVersion.toString()),
    reservationTxHash:
      status === 0 || !includeReservationTxHash
        ? undefined
        : await getEventTransactionHash(
            provider,
            authorization.destinationVault,
            "WithdrawalReserved",
            reservationId,
            authorization.notBefore,
          ),
  };
};

// Rotation and non-reservation must be established from the SAME finalized
// block before a signer-set refresh. getReservationState reads at latest with
// independent calls, which can mix heads: the reservation read can miss a
// version-N reservation that mines just before the rotation the version read
// observes. Overwriting the committed version then strands the reservation —
// release and refund verifiers both hold it to the original authorization
// digest. Reading both facts at one finalized block makes the orderings
// coherent: a reservation always precedes the rotation that would strand it
// (post-rotation reservations revert as StaleSignerSet), so any block that
// shows the rotation also shows the reservation. The confirmation floor is
// retained in addition to finalized status.
export const getConfirmedRotationState = async (
  authorization: WithdrawalAuthorization,
): Promise<{ signerSetVersion: bigint; reserved: boolean }> => {
  const destinationChainId = BigInt(authorization.destinationChainId);
  const numericDestinationChainId = Number(destinationChainId);
  if (!Number.isSafeInteger(numericDestinationChainId) ||
      numericDestinationChainId <= 0) {
    throw new Error("Invalid external destination chain ID");
  }
  const provider = getChainProvider(destinationChainId);
  const vault = new Contract(
    authorization.destinationVault,
    EXTERNAL_VAULT_ABI,
    provider,
  );
  const [latestBlock, finalizedBlock] = await Promise.all([
    provider.getBlockNumber(),
    getFinalizedBlockNumber(numericDestinationChainId),
  ]);
  const blockTag = Math.min(
    latestBlock - getDepositConfirmationPolicy(destinationChainId),
    finalizedBlock,
  );
  const [reservation, signerSetVersion] = await Promise.all([
    vault.reservations(getReservationId(authorization), { blockTag }),
    vault.signerSetVersion({ blockTag }),
  ]);
  return {
    signerSetVersion: BigInt(signerSetVersion.toString()),
    reserved: Number(reservation.status ?? reservation[0]) !== 0,
  };
};

const getVaultWithSigner = (
  authorization: WithdrawalAuthorization,
): {
  provider: JsonRpcProvider;
  vault: Contract;
} => {
  const chainId = BigInt(authorization.destinationChainId);
  const provider = getChainProvider(chainId);
  const kmsConfig = getExternalBridgeExecutorKmsConfig(chainId);
  if (!kmsConfig) {
    throw new Error(
      `CHAIN_${chainId}_EXTERNAL_BRIDGE_EXECUTOR workload-identity KMS is not configured`,
    );
  }
  return {
    provider,
    vault: new Contract(
      authorization.destinationVault,
      EXTERNAL_VAULT_ABI,
      new DigestKmsSigner(kmsConfig, provider),
    ),
  };
};

export const reserveWithdrawal = async (
  authorization: WithdrawalAuthorization,
): Promise<{ reservationId: string; transactionHash: string }> => {
  const { provider, vault } = getVaultWithSigner(authorization);
  const reservationId = getReservationId(authorization);
  const reservation = await vault.reservations(reservationId);
  const status = Number(reservation.status ?? reservation[0]);

  if (status === 0) {
    let signingIssues: ProcessingIssue[] = [];
    const signatures = await signWithdrawalAuthorization(authorization, issues => { signingIssues = issues; });
    const threshold = Number(await vault.attestationThreshold());
    if (signatures.length < threshold) {
      throw Object.assign(new Error(
        `External bridge attestation threshold requires ${threshold} signatures; configured ${signatures.length}`,
      ), { issues: signingIssues });
    }
    const transaction = await vault.reserve(authorization, signatures);
    const receipt = await transaction.wait();
    if (!receipt || receipt.status !== 1) {
      throw new Error(`Vault reservation failed: ${transaction.hash}`);
    }
    return { reservationId, transactionHash: receipt.hash };
  }
  if (status !== 1) {
    throw new Error(`Reservation ${reservationId} is not reservable`);
  }

  return {
    reservationId,
    transactionHash: await getEventTransactionHash(
      provider,
      authorization.destinationVault,
      "WithdrawalReserved",
      reservationId,
      authorization.notBefore,
    ),
  };
};

export const releaseWithdrawal = async (
  authorization: WithdrawalAuthorization,
  reservationId: string,
): Promise<string> => {
  const { provider, vault } = getVaultWithSigner(authorization);
  const reservation = await vault.reservations(reservationId);
  const status = Number(reservation.status ?? reservation[0]);

  if (status === 1) {
    const transaction = await vault.release(reservationId);
    const receipt = await transaction.wait();
    if (!receipt || receipt.status !== 1) {
      throw new Error(`Vault release failed: ${transaction.hash}`);
    }
    return receipt.hash;
  }
  if (status !== 2) {
    throw new Error(`Reservation ${reservationId} is not releasable`);
  }

  return getEventTransactionHash(
    provider,
    authorization.destinationVault,
    "WithdrawalReleased",
    reservationId,
    authorization.notBefore,
  );
};

export const cancelExpiredWithdrawal = async (
  authorization: WithdrawalAuthorization,
  reservationId: string,
): Promise<string> => {
  const { provider, vault } = getVaultWithSigner(authorization);
  const reservation = await vault.reservations(reservationId);
  const status = Number(reservation.status ?? reservation[0]);

  if (status === 1) {
    const transaction = await vault.cancelExpired(reservationId);
    const receipt = await transaction.wait();
    if (!receipt || receipt.status !== 1) {
      throw new Error(`Vault cancellation failed: ${transaction.hash}`);
    }
    return receipt.hash;
  }
  if (status !== 3) {
    throw new Error(`Reservation ${reservationId} is not cancellable`);
  }

  return getEventTransactionHash(
    provider,
    authorization.destinationVault,
    "WithdrawalCancelled",
    reservationId,
    authorization.notBefore,
  );
};
