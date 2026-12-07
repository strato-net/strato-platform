import { randomUUID } from "node:crypto";
import { processingIssueService } from "../services/processingIssueService";
import { config, getNativeRepresentationBridgeAddress, getNativeRepresentationBridgeDeploymentBlock, getBridgeCursorHeartbeatMs, getNativeScanMaxWindowsPerPoll, getDepositConfirmationPolicy, NATIVE_REDEMPTION_EVENT_SIGNATURE, NATIVE_ROUTED_REDEMPTION_EVENT_SIGNATURE, NATIVE_SCAN_WINDOW_BLOCKS, getDepositReconciliationDepth } from "../config";
import { getFinalizedBlockNumber, getVerificationBlockNumber, getVerifiedNativeLogs, getVerifiedBlockHash, isChainConfigured } from "../services/rpcService";
import { getNativeRedemptionChainIds, getNativeRedemptionCursorState, getRecordedNativeRedemptions, hasNativeRedemptionCursorRewind } from "../services/cirrusService";
import { advanceNativeRedemptionCursor, recordNativeDepositBatch } from "../services/bridgeService";
import { nativeBlockTrackingService } from "../services/nativeBlockTrackingService";
import { NativeDepositInfo, NativePendingRedemption, NativeQuarantinedLog, NativeRawRedemptionLog, NativeScanCheckpoint } from "../types";
import { logError, logInfo } from "../utils/logger";
import { healthMonitor } from "../utils/healthMonitor";
import { processingIssue } from "../utils/processingIssues";

import { ensureHexPrefix } from "../utils/utils";
import { matchesNativeDeposit, parseNativeDepositLog } from "../utils/nativeRedemption";

const rawLog = (log: any): NativeRawRedemptionLog => ({
  address: String(log.address).toLowerCase(),
  blockHash: String(log.blockHash).toLowerCase(),
  blockNumber: String(log.blockNumber).toLowerCase(),
  transactionHash: String(log.transactionHash).toLowerCase(),
  logIndex: String(log.logIndex).toLowerCase(),
  topics: log.topics.map((topic: string) => topic.toLowerCase()),
  data: String(log.data).toLowerCase(),
});

const quarantineId = (log: NativeRawRedemptionLog) =>
  `${log.transactionHash.slice(2)}:${BigInt(log.logIndex).toString()}`;

const quarantineEvidence = (entry: NativeQuarantinedLog) =>
  JSON.stringify({ id: entry.id, block: entry.block, log: entry.log });

const quarantineReleased = (entry: NativeQuarantinedLog) =>
  entry.history.some(status => status.status === "reconciled" || status.status === "replayed");

const nativeQuarantineContext = (chainId: number, entry: NativeQuarantinedLog) => ({
  source: "native" as const,
  chainId: String(chainId),
  bridge: config.nativeBridge.address!,
  reference: entry.id,
  stage: "redemption-quarantine",
});

export const pollChainNativeRedemptions = async (chainId: number) => {
  if (!Number.isSafeInteger(chainId) || chainId <= 0) throw new Error("Invalid native scan chain ID");
  const configuredBridge = getNativeRepresentationBridgeAddress(chainId);
  if (!configuredBridge || !/^(0x)?[0-9a-f]{40}$/i.test(configuredBridge) || /^(0x)?0{40}$/i.test(configuredBridge)) {
    throw new Error(`Native representation bridge is not configured for redemption chain ${chainId}`);
  }
  if (!isChainConfigured(chainId)) throw new Error(`RPC is not configured for native redemption chain ${chainId}`);
  const bridge = ensureHexPrefix(configuredBridge).toLowerCase();
  const deploymentBlock = getNativeRepresentationBridgeDeploymentBlock(chainId);
  const depth = getDepositReconciliationDepth();
  if (!Number.isSafeInteger(depth) || depth < 1 || depth >= NATIVE_SCAN_WINDOW_BLOCKS) throw new Error("Invalid native scan overlap");
  const [verificationHead, finalizedHead, cursorState, saved] = await Promise.all([
    getVerificationBlockNumber(chainId),
    getFinalizedBlockNumber(chainId),
    getNativeRedemptionCursorState(chainId, bridge),
    nativeBlockTrackingService.getCheckpoint(chainId),
  ]);
  const head = Math.max(0, Math.min(
    verificationHead - getDepositConfirmationPolicy(chainId),
    finalizedHead,
  ));
  if (cursorState.lastProcessedBlock === 0) {
    throw new Error(`Native redemption cursor is not initialized for chain ${chainId}`);
  }
  if (cursorState.lastProcessedBlock < deploymentBlock) {
    throw new Error(`Native redemption cursor ${cursorState.lastProcessedBlock} is before deployment block ${deploymentBlock} for chain ${chainId}`);
  }
  const observed = saved.lastObservedOnchainBlock;
  const lowerCursor = observed !== undefined && cursorState.lastProcessedBlock < observed;
  const eventBackedRewind = lowerCursor && !cursorState.depositsPaused &&
    await hasNativeRedemptionCursorRewind(chainId, bridge, cursorState.lastProcessedBlock);
  const ownerRewind = lowerCursor && (cursorState.depositsPaused || eventBackedRewind);
  const staleLowerRead = lowerCursor && !ownerRewind;
  const onchainBlock = staleLowerRead ? observed : cursorState.lastProcessedBlock;
  if (onchainBlock > head) {
    throw new Error(`Native redemption cursor ${onchainBlock} is ahead of confirmed head ${head} for chain ${chainId}`);
  }
  const bridgeChanged = !!saved.bridge && saved.bridge !== bridge;
  const localAhead = saved.block > head;
  if (localAhead && !ownerRewind) {
    throw new Error(`Native checkpoint ${saved.block} is ahead of confirmed head ${head} for chain ${chainId}`);
  }
  const localHashMismatch = !ownerRewind && !bridgeChanged && saved.hash && saved.block >= deploymentBlock &&
    saved.block <= head && await getVerifiedBlockHash(chainId, saved.block) !== saved.hash;
  const reset = ownerRewind || bridgeChanged || !!localHashMismatch || saved.block < deploymentBlock;
  const stateBlock = reset ? onchainBlock : Math.max(saved.block, onchainBlock);
  const stateAuditBlock = reset || saved.reconciliationBlock < deploymentBlock ||
    saved.reconciliationBlock > stateBlock ? deploymentBlock : saved.reconciliationBlock;
  const identity = (pending: NativePendingRedemption) =>
    `${pending.deposit.externalBridge.toLowerCase()}:${pending.deposit.externalRedemptionId}`;
  const now = Date.now();
  const pending = new Map<string, NativePendingRedemption>((saved.pendingRedemptions || []).map(entry => [identity(entry), {
    ...entry, observedAt: entry.observedAt ?? now,
  }]));
  const quarantined = new Map((saved.quarantinedLogs || []).map(entry => [entry.id, entry]));
  let checkpoint: NativeScanCheckpoint = { ...saved, block: stateBlock,
    reconciliationBlock: stateAuditBlock, confirmedHead: head,
    hash: reset || stateBlock !== saved.block ? undefined : saved.hash, bridge,
    lastObservedOnchainBlock: staleLowerRead ? observed : cursorState.lastProcessedBlock,
    forwardProgressAt: saved.forwardProgressAt ?? now, auditProgressAt: saved.auditProgressAt ?? now };
  const failures: unknown[] = [];
  const commit = async (progress: Partial<NativeScanCheckpoint>) => {
    const next = { ...checkpoint, ...progress, pendingRedemptions: [...pending.values()],
      quarantinedLogs: [...quarantined.values()] };
    await nativeBlockTrackingService.saveCheckpoint(chainId, next);
    checkpoint = next;
  };
  const scan = async (start: number, end: number) => {
    const before = await getVerifiedBlockHash(chainId, end);
    const logs = await getVerifiedNativeLogs(chainId, start, end, bridge,
      [NATIVE_REDEMPTION_EVENT_SIGNATURE, NATIVE_ROUTED_REDEMPTION_EVENT_SIGNATURE]);
    const blocks = new Map<number, string>();
    for (const log of logs) {
      const block = Number(BigInt(log.blockNumber));
      if (!blocks.has(block)) blocks.set(block, await getVerifiedBlockHash(chainId, block));
      if (blocks.get(block) !== log.blockHash.toLowerCase()) throw new Error("Native scan log is not canonical");
    }
    if (before !== await getVerifiedBlockHash(chainId, end)) throw new Error("Native scan reorg during log read");
    const redemptions: NativePendingRedemption[] = [];
    const malformed: NativeQuarantinedLog[] = [];
    for (const log of logs) {
      try {
        const deposit = parseNativeDepositLog(chainId, log);
        if (!deposit) continue;
        const entry = { deposit, block: Number(BigInt(log.blockNumber)), blockHash: log.blockHash.toLowerCase() };
        redemptions.push(entry);
      } catch (error) {
        const evidence = rawLog(log);
        const reason = ((error as Error).message || String(error)).slice(0, 512);
        malformed.push({
          id: quarantineId(evidence),
          block: Number(BigInt(evidence.blockNumber)),
          firstSeenAt: now,
          reason,
          log: evidence,
          history: [{ id: randomUUID(), status: "quarantined", at: now, reason }],
        });
      }
    }
    if (before !== await getVerifiedBlockHash(chainId, end)) throw new Error("Native scan reorg before checkpoint");
    return { hash: before, redemptions, malformed };
  };
  const retain = (entries: NativePendingRedemption[]) => {
    for (const entry of entries) pending.set(identity(entry), {
      ...entry, observedAt: pending.get(identity(entry))?.observedAt ?? now,
    });
  };
  const retainMalformed = (entries: NativeQuarantinedLog[]) => {
    for (const entry of entries) {
      const saved = quarantined.get(entry.id);
      if (saved && quarantineEvidence(saved) !== quarantineEvidence(entry)) {
        throw new Error(`Native quarantine evidence changed: ${entry.id}`);
      }
      if (!saved) quarantined.set(entry.id, entry);
    }
  };
  const runScan = async (name: string, action: () => Promise<void>) => {
    const check = `${name}:${chainId}`;
    if (!healthMonitor.beginPoll(check, config.polling.bridgeInInterval)) {
      failures.push(new Error(`Native scan is already running: ${check}`));
      return;
    }
    try { await action(); }
    catch (error) { healthMonitor.failPoll(check); failures.push(error); }
    finally { healthMonitor.finishPoll(check); }
  };
  if (!config.nativeBridge.address) throw new Error("Native bridge address not configured");
  const forwardWindows: { from: number; to: number; result: Awaited<ReturnType<typeof scan>> }[] = [];
  await runScan("nativeRedemptionForward", async () => {
    for (let window = 0; window < getNativeScanMaxWindowsPerPoll(); window++) {
      const from = Math.max(deploymentBlock, checkpoint.block - depth + 1);
      const to = Math.min(head, from + NATIVE_SCAN_WINDOW_BLOCKS - 1);
      const result = await scan(from, to);
      retain(result.redemptions);
      retainMalformed(result.malformed);
      const advanced = to !== checkpoint.block || result.hash !== checkpoint.hash;
      await commit({ block: to, hash: result.hash, bridge,
        forwardProgressAt: advanced ? now : checkpoint.forwardProgressAt });
      forwardWindows.push({ from, to, result });
      if (to >= head) break;
    }
  });
  // Independently sweep old history so omissions outside the overlap remain recoverable.
  const auditFrom = checkpoint.reconciliationBlock > checkpoint.block ?
    deploymentBlock : Math.max(deploymentBlock, checkpoint.reconciliationBlock);
  const auditTo = Math.min(checkpoint.block, auditFrom + NATIVE_SCAN_WINDOW_BLOCKS - 1);
  await runScan("nativeRedemptionAudit", async () => {
    const covered = forwardWindows.find(window => auditFrom >= window.from && auditTo <= window.to);
    const result = covered?.result || await scan(auditFrom, auditTo);
    retain(result.redemptions);
    retainMalformed(result.malformed);
    await commit({ reconciliationBlock: auditTo >= checkpoint.block ? deploymentBlock : auditTo + 1, auditProgressAt: now });
  });
  let quarantineChanged = false;
  for (const entry of quarantined.values()) {
    if (entry.history.some(status => status.status === "replayed")) continue;
    try {
      const deposit = parseNativeDepositLog(chainId, entry.log);
      if (!deposit) continue;
      const pendingIdentity = `${deposit.externalBridge.toLowerCase()}:${deposit.externalRedemptionId}`;
      const pendingEntry: NativePendingRedemption = {
        deposit,
        block: entry.block,
        blockHash: entry.log.blockHash,
        observedAt: pending.get(pendingIdentity)?.observedAt ?? entry.firstSeenAt,
      };
      pending.set(pendingIdentity, pendingEntry);
      entry.history.push({ id: randomUUID(), status: "replayed", at: now });
      quarantineChanged = true;
    } catch { /* Retry retained raw evidence on the next poll. */ }
  }
  try { if (quarantineChanged) await commit({}); }
  catch (error) { failures.push(error); }
  let pendingChanged = false;
  let processedRedemption = false;
  for (const externalBridge of new Set([...pending.values()].map(entry => entry.deposit.externalBridge))) {
    const entries = [...pending.values()].filter(entry => entry.deposit.externalBridge === externalBridge);
    let known: NativeDepositInfo[];
    try { known = await getRecordedNativeRedemptions(chainId, externalBridge, entries.map(entry => String(entry.deposit.externalRedemptionId))); }
    catch (error) { failures.push(error); continue; }
    for (const entry of entries) {
      const { deposit } = entry;
      const context = { source: "native" as const, chainId: String(chainId), bridge: config.nativeBridge.address,
        reference: `${deposit.externalBridge}:${deposit.externalRedemptionId}`, stage: "deposit-recording", token: deposit.representationToken };
      const existing = known.find(d => String(d.externalRedemptionId) === String(deposit.externalRedemptionId));
      let newlyRecorded = false;
      const recorded = await processingIssueService.run(context, async () => {
        if (entry.block > head || await getVerifiedBlockHash(chainId, entry.block) !== entry.blockHash) {
          throw new Error("Native pending redemption is not confirmed canonical evidence");
        }
        if (existing) {
          // A reused identity with different evidence needs investigation, never another payout.
          if (!matchesNativeDeposit(deposit, existing)) throw new Error("Native redemption identity has conflicting recorded evidence");
          return;
        }
        await recordNativeDepositBatch([deposit]);
        newlyRecorded = true;
      }, !!existing);
      if (recorded) {
        pending.delete(identity(entry));
        pendingChanged = true;
        processedRedemption ||= newlyRecorded;
      }
    }
  }
  try { if (pendingChanged) await commit({}); }
  catch (error) { failures.push(error); }
  if (!failures.length && !cursorState.depositsPaused) {
    const earliestBlockedBlock = [
      ...[...pending.values()].filter(entry => entry.deposit.externalBridge.toLowerCase() === bridge).map(entry => entry.block),
      ...[...quarantined.values()].filter(entry =>
        entry.log.address.toLowerCase() === bridge && !quarantineReleased(entry)).map(entry => entry.block),
    ].reduce((earliest, block) => Math.min(earliest, block), Number.POSITIVE_INFINITY);
    const safeTarget = Math.min(checkpoint.block,
      Number.isFinite(earliestBlockedBlock) ? earliestBlockedBlock - 1 : checkpoint.block);
    const heartbeatDue = now - (checkpoint.lastOnchainCursorUpdatedAt || 0) >= getBridgeCursorHeartbeatMs();
    if (safeTarget > onchainBlock && (processedRedemption || heartbeatDue)) {
      try {
        await advanceNativeRedemptionCursor(chainId, bridge, safeTarget);
        await commit({ lastObservedOnchainBlock: safeTarget, lastOnchainCursorUpdatedAt: now });
      } catch (error) { failures.push(error); }
    }
  }
  for (const entry of quarantined.values()) {
    const context = nativeQuarantineContext(chainId, entry);
    try {
      if (quarantineReleased(entry)) await processingIssueService.resolve(context);
      else if (await processingIssueService.due(context)) {
        await processingIssueService.record(context, Object.assign(
          new Error(`Quarantined native redemption log requires reconciliation: ${entry.reason}`),
          { issues: [processingIssue("QUARANTINE_REVIEW", { operation: "reconcileNativeQuarantine" })] },
        ));
      }
    } catch (error) { failures.push(error); }
  }
  if (failures.length) throw failures[0];
};

export const startNativeRedemptionPolling = () => {
  const poll = async () => {
    if (!healthMonitor.beginPoll("nativeRedemptions", config.polling.bridgeInInterval)) return;
    try {
      const [routeChains, journalChains] = await Promise.all([
        getNativeRedemptionChainIds(), nativeBlockTrackingService.getChainIds(),
      ]);
      const chainIds = [...new Set([...routeChains, ...journalChains])];
      const results = await Promise.allSettled(
        chainIds.map(pollChainNativeRedemptions),
      );
      const failed = results.find((result) => result.status === "rejected");
      if (failed?.status === "rejected") throw failed.reason;
    } catch (error) {
      healthMonitor.failPoll("nativeRedemptions");
      logError("NativeRedemptionPolling", error as Error, {
        operation: "startNativeRedemptionPolling",
      });
    } finally {
      healthMonitor.finishPoll("nativeRedemptions");
    }
  };

  const run = async () => {
    await poll();
    setTimeout(run, config.polling.bridgeInInterval);
  };

  void run();

  logInfo("NativeRedemptionPolling", "Started native redemption polling");
};
