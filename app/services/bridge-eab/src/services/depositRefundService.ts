import { verifierAuthorizationHeader } from "../utils/verifierAccessToken";
import { withSafeProposalQueue } from "./safeProposalService";
import { Contract, Interface, id, verifyTypedData } from "ethers";
import { promises as fs } from "node:fs";
import path from "node:path";
import { OperationType } from "@safe-global/types-kit";
import axios from "axios";
import { config, getNativeMintExecutorKmsConfig, getNativeVerifierUrls, getExternalBridgeExecutorKmsConfig, getExternalBridgeVerifierUrls, NATIVE_VERIFIER_REQUEST_TIMEOUT_MS, VERIFIER_REQUEST_TIMEOUT_MS } from "../config";
import { DEPOSIT_REFUND_ABI, DEPOSIT_REFUND_TYPES, NATIVE_REFUND_ABI, NATIVE_REFUND_TYPES } from "../config/bridgeAbi";
import { DepositRefundAuthorization, NativeDepositInfo, NativeRedemptionRefundAuthorization, NativeRefundProposal } from "../types";
import { getChainProvider, getTransactionReceiptsBatch } from "./rpcService";
import { getRecordedDepositReviews, getBridgeReviewRecords, getDepositRefundVault, getDepositRefundProposal, getNativeDepositRefundProposal, getNativeDepositRefundEvidence } from "./cirrusService";
import { recoverDepositObservation } from "./depositEventService";
import { getStratoNetworkId } from "./bridgeService";
import { execute, executeAsRelayer } from "../utils/stratoHelper";
import { safeChecksum } from "../utils/utils";
import { DigestKmsSigner } from "../utils/kmsSigner";
import { getEventTransactionHash } from "./externalWithdrawalService";
import {
  attestNativeRefund,
  requestVerifierQuorum,
} from "./settlementAttestationService";
import { processingIssueService } from "./processingIssueService";
import { verifierIssues } from "../utils/processingIssues";
import {
  verifyNativeRedemptionRefund,
  verifyNativeRedemptionsBatch,
} from "./nativeVerificationService";

const collectNativeRefundSignatures = async (
  chainId: number,
  depositId: string,
  bridge: Contract,
  domain: Record<string, unknown>,
  refund: NativeRedemptionRefundAuthorization,
): Promise<string[]> => {
  const urls = getNativeVerifierUrls(chainId);
  const threshold = Number(await bridge.attestationThreshold());
  if (
    !Number.isSafeInteger(threshold) ||
    threshold < 2 ||
    urls.length < threshold
  ) {
    throw new Error("Native refund verifier configuration does not satisfy quorum");
  }
  const responses = await Promise.allSettled(
    urls.map(async (url) =>
      axios.post(
        `${url}/v1/sign-native-refund`,
        { depositId, refund },
        {
          headers: await verifierAuthorizationHeader(url, chainId),
          timeout: NATIVE_VERIFIER_REQUEST_TIMEOUT_MS,
          maxRedirects: 0,
        },
      ),
    ),
  );
  const signatures: Array<{ signer: string; signature: string }> = [];
  const seen = new Set<string>();
  for (const response of responses) {
    if (response.status !== "fulfilled") continue;
    try {
      const signature = String(response.value.data?.signature || "");
      const claimed = safeChecksum(response.value.data?.attestationSigner);
      const recovered = safeChecksum(
        verifyTypedData(domain, NATIVE_REFUND_TYPES, refund, signature),
      );
      if (claimed !== recovered || seen.has(recovered.toLowerCase())) continue;
      if (!(await bridge.attestationSigners(recovered))) continue;
      seen.add(recovered.toLowerCase());
      signatures.push({ signer: recovered.toLowerCase(), signature });
    } catch {
      continue;
    }
  }
  if (signatures.length < threshold) {
    throw new Error(
      `Native refund verifier quorum unavailable: received ${signatures.length}, require ${threshold}`,
    );
  }
  return signatures
    .sort((a, b) => a.signer.localeCompare(b.signer))
    .slice(0, threshold)
    .map(({ signature }) => signature);
};

const proposeSafeRefundApproval = async (
  chainId: number, target: string, iface: Interface, approvalMethod: string,
  reviewDigest: string, requiredApprovalDeadline: bigint, latestTimestamp: bigint,
  queueKey: string, mismatchError: string, validityError: string, recordedHash: string | undefined,
): Promise<{ approved: false; proposalHash: string }> => {
  const safe = safeChecksum(config.safe.address!);
  const proposer = safeChecksum(config.safe.safeProposerAddress!);
  const approvalDeadline = latestTimestamp + BigInt(config.externalAssetBridge.manualReviewValiditySeconds);
  if (approvalDeadline < requiredApprovalDeadline) throw new Error(validityError);
  return withSafeProposalQueue(chainId, queueKey, async ({ apiKit, protocolKit }, saved) => {
    let nonce: number | undefined;
    const currentNonce = Number(await protocolKit.getNonce());
    if (!Number.isSafeInteger(currentNonce) || currentNonce < 0) throw new Error("Invalid Safe nonce");
    if (saved) {
      if (saved.safeAddress.toLowerCase() !== safe.toLowerCase() ||
          saved.safeTransactionData.to.toLowerCase() !== target.toLowerCase() ||
          String(saved.safeTransactionData.value) !== "0" ||
          Number(saved.safeTransactionData.operation) !== OperationType.Call) throw new Error(mismatchError);
      const decoded = iface.decodeFunctionData(approvalMethod, saved.safeTransactionData.data);
      const savedNonce = Number(saved.safeTransactionData.nonce);
      if (String(decoded[0]).toLowerCase() !== reviewDigest.toLowerCase() ||
          !Number.isSafeInteger(savedNonce) || savedNonce < 0 ||
          await protocolKit.getTransactionHash({ data: saved.safeTransactionData } as any) !== saved.safeTxHash) throw new Error(mismatchError);
      if (currentNonce <= savedNonce && BigInt(decoded[1]) > latestTimestamp) {
        try { await apiKit.getTransaction(saved.safeTxHash); }
        catch (error: any) {
          if (error.statusCode !== 404 && error.status !== 404 && error.response?.status !== 404) throw error;
          await apiKit.proposeTransaction(saved);
        }
        return { approved: false, proposalHash: saved.safeTxHash };
      }
      if (currentNonce <= savedNonce) nonce = savedNonce;
    }
    nonce ??= Number(await apiKit.getNextNonce(safe));
    if (!Number.isSafeInteger(nonce) || nonce < 0) throw new Error("Invalid Safe nonce");
    const data = iface.encodeFunctionData(approvalMethod, [reviewDigest, approvalDeadline]);
    const tx = await protocolKit.createTransaction({
      transactions: [{ to: target, value: "0", data, operation: OperationType.Call }],
      options: { nonce },
    });
    const safeHash = await protocolKit.getTransactionHash(tx);
    const signature = await protocolKit.signHash(safeHash);
    await apiKit.proposeTransaction({ safeAddress: safe, safeTransactionData: tx.data,
      safeTxHash: safeHash, senderAddress: proposer, senderSignature: signature.data });
    return { approved: false, proposalHash: safeHash };
  }, { hash: recordedHash, accepts: (data) => {
    try {
      return data.to.toLowerCase() === target.toLowerCase() &&
        String(iface.decodeFunctionData(approvalMethod, data.data)[0]).toLowerCase() === reviewDigest.toLowerCase();
    } catch { return false; }
  } });
};

const ensureNativeRedemptionRefundApproval = async (
  chainId: number, bridge: Contract, authorization: NativeRedemptionRefundAuthorization, latestTimestamp: bigint,
  recordedHash: string | undefined,
): Promise<{ approved: boolean; proposalHash?: string }> => {
  const reviewDigest = String(await bridge.redemptionRefundReviewDigest(authorization));
  const requiredApprovalDeadline = BigInt(authorization.deadline);
  if (BigInt(await bridge.redemptionRefundApprovalDeadline(reviewDigest)) >= requiredApprovalDeadline) return { approved: true };
  return proposeSafeRefundApproval(
    chainId, safeChecksum(authorization.destinationBridge), new Interface(NATIVE_REFUND_ABI),
    "approveRedemptionRefund", reviewDigest, requiredApprovalDeadline, latestTimestamp,
    `native-refund-approval:${reviewDigest}`,
    "Persisted native refund approval does not match this refund",
    "Native refund Safe approval validity is shorter than verifier authorization validity",
    recordedHash,
  );
};

// A refund cannot precede the deposit or burn it returns, so that transaction's block bounds the event search.
const receiptBlockTimestamp = async (provider: ReturnType<typeof getChainProvider>, receipt: any): Promise<string> => {
  if (!receipt || receipt.__rpcDisagreement) throw new Error("Original receipt unavailable for refund recovery");
  const block = await provider.getBlock(Number(BigInt(receipt.blockNumber)));
  if (!block) throw new Error("Original block unavailable for refund recovery");
  return String(block.timestamp);
};

export const recoverNativeDepositRefund = async (d: NativeDepositInfo): Promise<void> => {
  if (Number(d.bridgeStatus) !== 7) throw new Error("Native refund decision is unavailable");
  const verified = await verifyNativeRedemptionsBatch([d]);
  if (verified.get(d.depositId) !== true) throw new Error("Native refund requires verified original burn evidence");
  const chainId = Number(d.externalChainId);
  if (!Number.isSafeInteger(chainId) || chainId <= 0) throw new Error("Invalid native refund chain configuration");
  const provider = getChainProvider(BigInt(chainId));
  const destination = safeChecksum(d.externalBridge);
  const iface = new Interface(NATIVE_REFUND_ABI);
  const bridge = new Contract(destination, NATIVE_REFUND_ABI, provider);
  let hash: string;
  if (await bridge.refundedRedemptions(d.externalRedemptionId)) {
    const burnReceipt = (await getTransactionReceiptsBatch(chainId, [d.externalTxHash])).get(d.externalTxHash);
    hash = await getEventTransactionHash(provider, destination, "RedemptionRefunded", String(d.externalRedemptionId), await receiptBlockTimestamp(provider, burnReceipt), iface);
  } else {
    const block = await provider.getBlock("latest");
    if (!block) throw new Error("Native refund RPC unavailable");
    const [validityValue, signerSetVersion] = await Promise.all([
      bridge.maxAttestationValiditySeconds(),
      bridge.signerSetVersion(),
    ]);
    const validity = BigInt(validityValue);
    const latestTimestamp = BigInt(block.timestamp);
    const reviewValidity = BigInt(config.externalAssetBridge.manualReviewValiditySeconds);
    const deadline = latestTimestamp + (validity < reviewValidity ? validity : reviewValidity);
    let a: NativeRedemptionRefundAuthorization = { sourceChainId: String(await getStratoNetworkId()), sourceBridge: safeChecksum(config.nativeBridge.address!),
      destinationChainId: String(chainId), destinationBridge: destination, redemptionId: String(d.externalRedemptionId),
      representationToken: safeChecksum(d.representationToken), recipient: safeChecksum(d.externalSender),
      amount: d.stratoTokenAmount, deadline: String(deadline), signerSetVersion: String(signerSetVersion) };
    const reviewDigest = String(await bridge.redemptionRefundReviewDigest(a));
    const approvedUntil = BigInt(await bridge.redemptionRefundApprovalDeadline(reviewDigest));
    if (approvedUntil > latestTimestamp && approvedUntil < deadline) {
      a = { ...a, deadline: String(approvedUntil) };
    }
    const domain = { name: "StratoNativeRepresentationBridge", version: "1", chainId, verifyingContract: destination };
    const signatures = await collectNativeRefundSignatures(
      chainId,
      d.depositId,
      bridge,
      domain,
      a,
    );
    const recorded = await getNativeDepositRefundProposal(d.depositId);
    const approval = await ensureNativeRedemptionRefundApproval(
      chainId,
      bridge,
      a,
      latestTimestamp,
      recorded,
    );
    if (!approval.approved) {
      if (
        approval.proposalHash &&
        recorded?.replace(/^0x/i, "").toLowerCase() !==
          approval.proposalHash.slice(2).toLowerCase()
      ) {
        await execute({
          contractName: "StratoNativeBridge",
          contractAddress: config.nativeBridge.address!,
          method: "recordDepositRefundProposal",
          args: {
            depositId: d.depositId,
            proposalHash: approval.proposalHash,
          },
        });
      }
      return;
    }
    const data = iface.encodeFunctionData("refundRedemption", [a, signatures]);
    const executorKms = getNativeMintExecutorKmsConfig(chainId);
    const executor = executorKms
      ? new DigestKmsSigner(executorKms, provider)
      : undefined;
    if (
      executor &&
      await bridge.hasRole(id("MINT_EXECUTOR_ROLE"), await executor.getAddress())
    ) {
      const tx = await (bridge.connect(executor) as Contract).refundRedemption(
        a,
        signatures,
      );
      const receipt = await tx.wait();
      if (!receipt || receipt.status !== 1) throw new Error("Native deposit refund failed");
      hash = receipt.hash;
    } else {
      const safe = safeChecksum(config.safe.address!);
      if (!await bridge.hasRole(id("MINT_EXECUTOR_ROLE"), safe)) throw new Error("Native refund Safe is not an authorized mint executor");
      await withSafeProposalQueue(chainId, `refund:${destination}:${d.externalRedemptionId}`, async ({ apiKit, protocolKit }, saved) => {
      const journal = path.join(process.cwd(), "data", "native-refunds", `${chainId}-${destination}-${d.externalRedemptionId}.json`);
      let proposal: NativeRefundProposal | undefined;
      try { proposal = JSON.parse(await fs.readFile(journal, "utf8")); }
      catch (error: any) { if (error.code !== "ENOENT") throw error; }
      if (!proposal && saved) proposal = { hash: saved.safeTxHash, nonce: saved.safeTransactionData.nonce,
        deadline: String(iface.decodeFunctionData("refundRedemption", saved.safeTransactionData.data)[0].deadline),
        data: saved.safeTransactionData, signature: saved.senderSignature };
      let nonce: number | undefined;
      if (proposal) {
        if (!/^0x[0-9a-f]{64}$/i.test(proposal.hash) || !/^\d+$/.test(proposal.deadline) || !Number.isSafeInteger(proposal.nonce) ||
            !proposal.data || proposal.data.to?.toLowerCase() !== destination.toLowerCase() ||
            String(proposal.data.value) !== "0" || Number(proposal.data.operation) !== OperationType.Call ||
            Number(proposal.data.nonce) !== proposal.nonce) throw new Error("Invalid native refund proposal journal");
        const decoded = iface.decodeFunctionData("refundRedemption", proposal.data.data)[0];
        const immutable = {
          sourceChainId: a.sourceChainId,
          sourceBridge: a.sourceBridge,
          destinationChainId: a.destinationChainId,
          destinationBridge: a.destinationBridge,
          redemptionId: a.redemptionId,
          representationToken: a.representationToken,
          recipient: a.recipient,
          amount: a.amount,
        };
        for (const [field, value] of Object.entries(immutable)) {
          if (String(decoded[field]).toLowerCase() !== String(value).toLowerCase()) throw new Error("Native refund proposal does not match this deposit");
        }
        if (String(decoded.deadline) !== proposal.deadline || BigInt(decoded.signerSetVersion) <= 0n) {
          throw new Error("Invalid native refund proposal journal");
        }
        if (await protocolKit.getTransactionHash({ data: proposal.data } as any) !== proposal.hash) throw new Error("Native refund proposal hash mismatch");
        const currentNonce = Number(await protocolKit.getNonce());
        const authorizationStale =
          BigInt(proposal.deadline) <= BigInt(block.timestamp) ||
          BigInt(decoded.signerSetVersion) !== BigInt(a.signerSetVersion);
        if (authorizationStale || currentNonce > proposal.nonce) {
          nonce = currentNonce > proposal.nonce ? undefined : proposal.nonce;
          proposal = undefined;
        }
      }
      if (!proposal) {
        nonce ??= Number(await apiKit.getNextNonce(safe));
        const tx = await protocolKit.createTransaction({ transactions: [{ to: destination, value: "0", data, operation: OperationType.Call }], options: { nonce } });
        const safeHash = await protocolKit.getTransactionHash(tx);
        const signature = await protocolKit.signHash(safeHash);
        proposal = { hash: safeHash, nonce, deadline: a.deadline, data: tx.data, signature: signature.data };
        await fs.mkdir(path.dirname(journal), { recursive: true });
        const file = await fs.open(`${journal}.tmp`, "w", 0o600);
        try { await file.writeFile(JSON.stringify(proposal)); await file.sync(); } finally { await file.close(); }
        await fs.rename(`${journal}.tmp`, journal);
      }
      let published = false;
      try { await apiKit.getTransaction(proposal.hash); published = true; }
      catch (error: any) { if (error.status !== 404 && error.response?.status !== 404 && !/not found/i.test(error.message || "")) throw error; }
      if (!published) await apiKit.proposeTransaction({ safeAddress: safe, safeTransactionData: proposal.data, safeTxHash: proposal.hash,
        senderAddress: config.safe.safeProposerAddress!, senderSignature: proposal.signature });
      if (recorded?.replace(/^0x/i, "").toLowerCase() !== proposal.hash.slice(2).toLowerCase()) {
        await execute({ contractName: "StratoNativeBridge", contractAddress: config.nativeBridge.address!,
          method: "recordDepositRefundProposal", args: { depositId: d.depositId, proposalHash: proposal.hash } });
      }
      }, { hash: recorded, accepts: (data) => {
        try {
          return data.to.toLowerCase() === destination.toLowerCase() &&
            String(iface.decodeFunctionData("refundRedemption", data.data)[0].redemptionId) === a.redemptionId;
        } catch { return false; }
      } });
      return;
    }
  }
  await verifyNativeRedemptionRefund(d, hash);
  const recorded = await getNativeDepositRefundEvidence(d.depositId);
  if (recorded?.replace(/^0x/i, "").toLowerCase() !== hash.replace(/^0x/i, "").toLowerCase()) {
    await execute({ contractName: "StratoNativeBridge", contractAddress: config.nativeBridge.address!,
      method: "recordDepositRefundEvidence", args: { depositId: d.depositId, refundTxHash: hash } });
  }
  await attestNativeRefund(d, hash);
  await executeAsRelayer({
    contractName: "StratoNativeBridge",
    contractAddress: config.nativeBridge.address!,
    method: "finalizeDepositRefund",
    args: { depositId: d.depositId, refundTxHash: hash },
  });
};

const ensureExternalDepositRefundApproval = async (
  chainId: number,
  vault: Contract,
  authorization: DepositRefundAuthorization,
  latestTimestamp: bigint,
  recordedHash: string | undefined,
): Promise<{ approved: boolean; proposalHash?: string }> => {
  const reviewDigest = String(await vault.depositRefundReviewDigest(authorization));
  const requiredApprovalDeadline = BigInt(authorization.deadline);
  if (BigInt(await vault.depositRefundApprovalDeadline(reviewDigest)) >= requiredApprovalDeadline) return { approved: true };
  return proposeSafeRefundApproval(
    chainId, safeChecksum(authorization.destinationVault), new Interface(DEPOSIT_REFUND_ABI),
    "approveDepositRefund", reviewDigest, requiredApprovalDeadline, latestTimestamp,
    `deposit-refund:${reviewDigest}`,
    "Persisted deposit refund approval does not match this refund",
    "Deposit refund Safe approval validity is shorter than verifier authorization validity",
    recordedHash,
  );
};

export const recoverExternalDepositRefund = async (chainId: number, router: string, id: string): Promise<void> => {
  const records = await getRecordedDepositReviews(chainId, { depositRouter: router, depositId: id }, "8");
  if (records.length !== 1) throw new Error("Deposit refund decision is unavailable");
  const record = records[0];
  const receipt = (await getTransactionReceiptsBatch(chainId, [record.externalTxHash])).get(record.externalTxHash);
  const observed = recoverDepositObservation(record, receipt, true);
  const deposit = { ...observed, stratoToken: observed.targetStratoToken,
    action: "action" in observed ? observed.action : "0", actionToken: "actionToken" in observed ? observed.actionToken : "0x" + "0".repeat(40),
    minFinalOut: "minFinalOut" in observed ? observed.minFinalOut : "0" };
  const provider = getChainProvider(BigInt(chainId));
  const vaultAddress = safeChecksum(await getDepositRefundVault(chainId, router, id));
  const vault = new Contract(vaultAddress, DEPOSIT_REFUND_ABI, provider);
  const [block, version, validity] = await Promise.all([provider.getBlock("latest"), vault.signerSetVersion(), vault.maxAuthorizationValiditySeconds()]);
  if (!block) throw new Error("Refund RPC unavailable");
  const latestTimestamp = BigInt(block.timestamp);
  const authorizationValidity = BigInt(validity);
  const reviewValidity = BigInt(config.externalAssetBridge.manualReviewValiditySeconds);
  const deadline = latestTimestamp +
    (authorizationValidity < reviewValidity ? authorizationValidity : reviewValidity);
  let a: DepositRefundAuthorization = {
    sourceChainId: String(await getStratoNetworkId()), sourceBridge: safeChecksum(config.externalAssetBridge.address!),
    destinationChainId: String(chainId), destinationVault: vaultAddress, depositRouter: safeChecksum(router), depositId: id,
    token: safeChecksum(record.externalToken), recipient: safeChecksum(record.externalSender), amount: record.externalTokenAmount,
    deadline: String(deadline), signerSetVersion: String(version),
  };
  const refundId = await vault.depositRefundId(a.depositRouter, id);
  let refundTxHash: string;
  if (await vault.refundedDeposits(refundId)) {
    refundTxHash = await getEventTransactionHash(provider, vaultAddress, "DepositRefunded", refundId, await receiptBlockTimestamp(provider, receipt), new Interface(DEPOSIT_REFUND_ABI));
  } else {
    const reviewDigest = String(await vault.depositRefundReviewDigest(a));
    const approvedUntil = BigInt(await vault.depositRefundApprovalDeadline(reviewDigest));
    if (approvedUntil > latestTimestamp && approvedUntil < deadline) {
      a = { ...a, deadline: String(approvedUntil) };
    }
    const recorded = await getDepositRefundProposal(chainId, router, id);
    const approval = await ensureExternalDepositRefundApproval(chainId, vault, a, latestTimestamp, recorded);
    if (!approval.approved) {
      if (approval.proposalHash && recorded?.replace(/^0x/i, "").toLowerCase() !== approval.proposalHash.slice(2).toLowerCase()) {
        await execute({ contractName: "ExternalAssetBridge", contractAddress: config.externalAssetBridge.address!,
          method: "recordDepositRefundProposal", args: { externalChainId: chainId, depositRouter: router,
            depositId: id, proposalHash: approval.proposalHash } });
      }
      return;
    }
    const urls = getExternalBridgeVerifierUrls(BigInt(chainId));
    const threshold = Number(await vault.attestationThreshold());
    if (threshold < 2 || threshold > urls.length) throw new Error("Invalid refund verifier configuration");
    const domain = { name: "ExternalBridgeVault", version: "1", chainId, verifyingContract: vaultAddress };
    const signatures = new Map<string, string>();
    const results = await Promise.allSettled(urls.map(async (url) => {
      const { data } = await axios.post(`${url}/v1/sign-deposit-refund`, { authorization: a, deposit }, {
        timeout: VERIFIER_REQUEST_TIMEOUT_MS, maxRedirects: 0, headers: await verifierAuthorizationHeader(url, chainId),
      });
      const signer = verifyTypedData(domain, DEPOSIT_REFUND_TYPES, a, data.signature).toLowerCase();
      if (!(await vault.attestationSigners(signer))) throw new Error("Unregistered deposit refund signer");
      signatures.set(signer, data.signature);
    }));
    if (signatures.size < threshold) throw Object.assign(new Error("Deposit refund verifier quorum unavailable"), {
      issues: results.flatMap((r, i) => r.status === "rejected" ? verifierIssues(r.reason, i) : []),
    });
    const kms = getExternalBridgeExecutorKmsConfig(BigInt(chainId));
    if (!kms) throw new Error("External refund executor is not configured");
    const signedVault = vault.connect(new DigestKmsSigner(kms, provider)) as Contract;
    const tx = await signedVault.refundDeposit(a, [...signatures].sort(([x], [y]) => x.localeCompare(y)).map(([, signature]) => signature));
    const receipt = await tx.wait();
    if (!receipt || receipt.status !== 1) throw new Error("External deposit refund failed");
    refundTxHash = receipt.hash;
  }
  await requestVerifierQuorum(chainId, "/v1/attest-deposit-refund", { authorization: a, deposit, refundTxHash });
  await execute({ contractName: "ExternalAssetBridge", contractAddress: config.externalAssetBridge.address!,
    method: "finalizeDepositRefund", args: { externalChainId: chainId, depositRouter: router, depositId: id, refundTxHash } });
};

export const processPendingDepositRefunds = async (): Promise<void> => {
  const records = await getBridgeReviewRecords();
  for (const row of records.deposits.filter(row => Number(row.value.status) === 8)) {
    await processingIssueService.run({ source: "eab", chainId: String(row.key), bridge: config.externalAssetBridge.address!,
      reference: `${row.key2}:${row.key3}`, stage: "deposit-refund", token: row.value.stratoToken }, async () => {
      const chainId = Number(row.key);
      if (!Number.isSafeInteger(chainId) || chainId <= 0) throw new Error("Invalid refund chain configuration");
      await recoverExternalDepositRefund(chainId, row.key2!, String(row.key3));
    });
  }
  for (const row of records.nativeDeposits.filter(row => Number(row.value.bridgeStatus) === 7)) {
    const deposit = { ...row.value, depositId: String(row.key) } as NativeDepositInfo;
    await processingIssueService.run({ source: "native", chainId: String(deposit.externalChainId), bridge: config.nativeBridge.address!,
      reference: deposit.depositId, stage: "deposit-refund", token: deposit.stratoToken }, () => recoverNativeDepositRefund(deposit));
  }
};
