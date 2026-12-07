import { processingIssueService, depositProcessingContext } from "../services/processingIssueService";
import { healthMonitor } from "../utils/healthMonitor";
import { processingIssue } from "../utils/processingIssues";
import { reconcileRecordedDepositReviews } from "../services/depositRecoveryService";
import {
  config,
  DEPOSIT_EVENT_SIGNATURES,
  DEPOSIT_WS_RECONNECT_BASE_MS,
  DEPOSIT_WS_RECONNECT_MAX_MS,
  getDepositReconciliationDepth,
  getDepositConfirmationPolicy,
  getChainWsRpcUrl,
  getMissingReceiptGraceMs,
  getReviewRecordRetryMs,
  getSettlementRetryGraceMs,
  getBridgeCursorHeartbeatMs,
  WAD,
} from "../config";
import { WebSocketProvider } from "ethers";
import {
  getEnabledChains,
  getAssetInfo,
  getBridgeInfo,
  getExternalBridgeRebaseFactors,
  getRebaseRequiredRoutes,
  getRouteRebaseKey,
  getDepositReviewApprovals,
} from "../services/cirrusService";
import {
  recordDepositForReview,
  settleDeposit,
  settleRoutedDeposit,
  confirmReviewedDeposit,
} from "../services/bridgeService";
import { blockTrackingService } from "../services/blockTrackingService";
import { depositAuditCursor, planDepositAuditRanges } from "../services/depositAuditCursor";
import {
  ActionDepositArgs,
  ChainInfo,
  DepositArgs,
  EabScannerHealth,
  NonEmptyArray,
  RouteDepositArgs,
} from "../types";
import {
  getCurrentBlockNumber,
  getBlockTimestamp,
  getChainLogs,
  getDepositAuditLogs,
  isChainConfigured,
} from "../services/rpcService";
import { logError, logInfo } from "../utils/logger";
import { isTransportRouteError } from "../utils/routeFailure";
import {
  classifyDepositLogs,
  RawDepositLog,
} from "../services/depositEventService";
import { SettlementVerifierManualReviewRequired } from "../services/settlementAttestationService";
import {
  depositQuarantineService,
  quarantineDeposit,
  quarantineDepositLog,
} from "../services/depositQuarantineService";
import {
  clampCursorToPending,
  depositStateService,
  shouldRecordReview,
} from "../services/depositStateService";
import {
  depositIdentity,
  verifyDetectedDepositsBatch,
} from "../services/verificationService";
import { depositMetricsService } from "../services/depositMetricsService";
import { fetchRouteSteps } from "../services/routeQuoteService";
import { convertToStratoDecimals } from "../utils/utils";

const AUTO_ROUTE_ACTION = "4";
const DEFAULT_LOGS_SPAN = 800;
const MAX_WINDOWS_PER_TICK = 30;
const normalizeAddress = (value: string): string =>
  value.toLowerCase().replace(/^0x/, "");

const realtimeProviders = new Map<
  number,
  { provider: WebSocketProvider; routerKey: string }
>();
const realtimeRetries = new Map<number, { delay: number; retryAt: number }>();

const getLogsSpan = (chainId: number): number =>
  Number(process.env[`CHAIN_${chainId}_LOGS_SPAN`]) || DEFAULT_LOGS_SPAN;

export const planLogWindows = (
  fromBlock: number,
  toBlock: number,
  span: number,
  cap: number,
): Array<[number, number]> => {
  const windows: Array<[number, number]> = [];
  let from = fromBlock;
  for (let i = 0; i < cap && from <= toBlock; i++) {
    const to = Math.min(from + span - 1, toBlock);
    windows.push([from, to]);
    from = to + 1;
  }
  return windows;
};

export const shouldAdvanceEabCursor = (
  target: number,
  effectiveOnchainBlock: number,
  depositActivity: boolean,
  heartbeatDue: boolean,
): boolean =>
  target > effectiveOnchainBlock && (depositActivity || heartbeatDue);

export const getRoutedDepositAmount = async (
  deposit: DepositArgs | ActionDepositArgs,
  externalDecimals: number,
  loadRequiredRoutes = getRebaseRequiredRoutes,
  loadFactors = getExternalBridgeRebaseFactors,
): Promise<bigint> => {
  const amount = convertToStratoDecimals(
    deposit.externalTokenAmount,
    externalDecimals,
  );
  const requiredRoutes = await loadRequiredRoutes();
  const routeKey = getRouteRebaseKey(
    deposit.externalToken,
    deposit.externalChainId,
    deposit.targetStratoToken,
  );
  if (!requiredRoutes.has(routeKey)) return amount;

  const factors = await loadFactors([deposit.targetStratoToken]);
  const stratoKey = deposit.targetStratoToken.toLowerCase().replace(/^0x/, "");
  const factor = factors.get(stratoKey);
  if (!factor || factor <= 0n) {
    throw new Error(`Rebase factor unavailable for required route ${routeKey}`);
  }
  return (amount * WAD) / factor;
};

export const attemptDepositSettlement = async <T extends DepositArgs>(
  deposit: T,
  submit: (deposit: T) => Promise<string | null> = settleDeposit,
): Promise<{ error: Error | null; transactionHash: string | null }> => {
  try {
    return { error: null, transactionHash: await submit(deposit) };
  } catch (error) {
    return { error: error as Error, transactionHash: null };
  }
};

export const attemptRoutedSettlementWithFallback = async (
  deposit: RouteDepositArgs,
  submitRoute: (deposit: RouteDepositArgs) => Promise<string | null> =
    settleRoutedDeposit,
  submitFallback: (deposit: DepositArgs) => Promise<string | null> =
    settleDeposit,
): Promise<{ error: Error | null; transactionHash: string | null; usedFallback: boolean }> => {
  const routeAttempt = await attemptDepositSettlement(deposit, submitRoute);
  if (!routeAttempt.error || isTransportRouteError(routeAttempt.error)) {
    return { ...routeAttempt, usedFallback: false };
  }
  const fallbackAttempt = await attemptDepositSettlement(deposit, submitFallback);
  return {
    ...fallbackAttempt,
    usedFallback: true,
  };
};

const ingestDiscoveredDeposits = async (
  externalChainId: number,
  logs: RawDepositLog[],
  reviewRetryMs: number,
): Promise<boolean> => {
  const seen = new Set<string>();
  const unique = logs.filter((log) => {
    const key = `${log.transactionHash}:${log.logIndex}`.toLowerCase();
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
  const classified = classifyDepositLogs(unique, externalChainId);
  for (const quarantined of classified.quarantinedLogs) {
    await quarantineDepositLog(externalChainId, quarantined.log, quarantined.error);
  }
  let activity = false;
  for (const deposit of [...classified.standardDeposits, ...classified.actionDeposits]) {
    try {
      deposit.externalBlockTimestamp = await getBlockTimestamp(externalChainId, deposit.externalBlockNumber);
    } catch {
      deposit.externalBlockTimestamp = deposit.detectedAt;
    }
    const pending = await depositStateService.upsert(deposit);
    if (shouldRecordReview(pending, reviewRetryMs)) {
      const recorded = await recordReviewOnce(pending.deposit);
      activity ||= recorded;
    }
  }
  for (const transactionHash of new Set(
    [...classified.standardDeposits, ...classified.actionDeposits].map(deposit => deposit.externalTxHash),
  )) {
    await depositQuarantineService.markRawTransactionReplayed(externalChainId, transactionHash);
  }
  return activity;
};

const auditDepositDiscovery = async (
  externalChainId: number,
  depositRouters: string[],
  currentBlock: number,
  reviewRetryMs: number,
): Promise<boolean> => {
  const head = Math.max(0, currentBlock - getDepositConfirmationPolicy(externalChainId));
  const { ranges, nextReconciliation } = planDepositAuditRanges(
    head,
    await depositAuditCursor.get(externalChainId),
    getLogsSpan(externalChainId),
  );
  const logs: RawDepositLog[] = [];
  for (const [from, to] of ranges) {
    logs.push(...await getDepositAuditLogs(externalChainId, from, to, depositRouters, [...DEPOSIT_EVENT_SIGNATURES]) as RawDepositLog[]);
  }
  const activity = await ingestDiscoveredDeposits(externalChainId, logs, reviewRetryMs);
  await depositAuditCursor.set(externalChainId, nextReconciliation);
  return activity;
};

const recordReviewOnce = async (
  deposit: DepositArgs | ActionDepositArgs,
): Promise<boolean> => {
  const context = depositProcessingContext(deposit, "deposit-review-record");
  if (!await processingIssueService.due(context)) return false;
  await depositStateService.markReviewAttempted(deposit);
  try {
    const transactionHash = await recordDepositForReview(deposit);
    await depositStateService.markReviewRecorded(deposit);
    await depositQuarantineService.markDepositReviewHandoff(deposit);
    await processingIssueService.resolve(context);
    return transactionHash !== null;
  } catch (error) {
    await processingIssueService.record(context, error);
    return false;
  }
};

export const syncEabQuarantineIssues = async (externalChainId?: number): Promise<void> => {
  for (const record of await depositQuarantineService.list()) {
    if (record.type !== "raw" ||
        (externalChainId !== undefined && record.externalChainId !== externalChainId)) continue;
    const context = {
      source: "eab" as const,
      chainId: String(record.externalChainId),
      bridge: config.externalAssetBridge.address!,
      reference: record.id,
      stage: "deposit-quarantine",
    };
    const released = record.history.some(status => status.status === "replayed" || status.status === "reconciled");
    if (released) await processingIssueService.resolve(context);
    else if (await processingIssueService.due(context)) {
      await processingIssueService.record(context, Object.assign(
        new Error(`Quarantined external deposit log requires reconciliation: ${record.reason}`),
        { issues: [processingIssue("QUARANTINE_REVIEW", { operation: "reconcileDepositQuarantine" })] },
      ));
    }
  }
};

export const getEabScannerHealth = async (): Promise<Record<string, EabScannerHealth>> => {
  const [health, auditCursors, quarantines] = await Promise.all([
    blockTrackingService.getHealth(),
    depositAuditCursor.getAll(),
    depositQuarantineService.list(),
  ]);
  const raw = quarantines.filter(record => record.type === "raw");
  const now = Date.now();
  for (const chainId of new Set([
    ...Object.keys(health).map(Number),
    ...Object.keys(auditCursors).map(Number),
    ...raw.map(record => record.externalChainId),
  ])) {
    const chain = String(chainId);
    const unresolved = raw.filter(record => record.externalChainId === chainId &&
      !record.history.some(status => status.status === "replayed" || status.status === "reconciled"));
    health[chain] ||= {
      localBlock: 0, onchainBlock: null, confirmedHead: null, forwardLag: null,
      caughtUp: false, forwardStalled: false, auditCursor: 0,
      quarantineCount: 0, oldestQuarantineAgeMs: null,
    };
    health[chain].auditCursor = auditCursors[chain] || 0;
    health[chain].quarantineCount = unresolved.length;
    health[chain].oldestQuarantineAgeMs = unresolved.length
      ? Math.max(...unresolved.map(record => Math.max(0, now - record.firstSeenAt)))
      : null;
  }
  return health;
};

const pollChainForDepositsUnlocked = async (chainInfo: ChainInfo) => {
  const externalChainId = chainInfo.externalChainId;
  let depositActivity = false;
  const depositRouters = chainInfo.depositRouters?.length
    ? chainInfo.depositRouters
    : [chainInfo.depositRouter];
  try {
    await reconcileRecordedDepositReviews(externalChainId);
  } catch (error) {
    logError("DepositRecovery", error as Error, { externalChainId });
  }
  const reviewRetryMs = getReviewRecordRetryMs();
  const reviewedDeposits =
    await depositStateService.listReviews(externalChainId);
  for (const reviewed of reviewedDeposits) {
    if (reviewed.reviewRecordedOnchain) {
      await depositQuarantineService.markDepositReviewHandoff(reviewed.deposit);
    }
    if (!shouldRecordReview(reviewed, reviewRetryMs)) continue;
    depositActivity = await recordReviewOnce(reviewed.deposit) || depositActivity;
  }
  if (reviewedDeposits.length) {
    try {
      const approvals = await getDepositReviewApprovals(externalChainId);
      for (const { deposit } of reviewedDeposits) {
        if (!approvals.has(`${normalizeAddress(deposit.depositRouter)}:${deposit.depositId}`)) continue;
        depositActivity = await processingIssueService.run(
          depositProcessingContext(deposit),
          () => confirmReviewedDeposit(externalChainId, deposit.depositRouter, deposit.depositId),
        ) || depositActivity;
      }
    } catch (error) {
      logError("DepositRecovery", error as Error, { operation: "readDepositApprovals", externalChainId });
    }
  }
  const blockchainLastProcessedBlock = chainInfo.lastProcessedBlock;
  // Get the effective last processed block (max of blockchain and local storage)
  const lastProcessedBlock = await blockTrackingService.getEffectiveLastProcessedBlock(
    externalChainId,
    blockchainLastProcessedBlock
  );
  const effectiveOnchainBlock = await blockTrackingService.getEffectiveOnchainBlock(
    externalChainId,
    blockchainLastProcessedBlock,
  );
  const scanCursor = lastProcessedBlock;

  if (!isChainConfigured(externalChainId)) return;

  depositActivity = await ingestDiscoveredDeposits(
    externalChainId,
    (await depositQuarantineService.listRawForRetry(externalChainId)).map(record => record.log),
    reviewRetryMs,
  ) || depositActivity;
  const currentBlock = await getCurrentBlockNumber(externalChainId);
  const confirmedHead = Math.max(0, currentBlock - getDepositConfirmationPolicy(externalChainId));
  try {
    depositActivity = await auditDepositDiscovery(
      externalChainId, depositRouters, currentBlock, reviewRetryMs,
    ) || depositActivity;
  } catch (error) {
    logError("DepositRecovery", error as Error, { operation: "auditDepositDiscovery", externalChainId });
  }
  const windows =
    currentBlock > scanCursor
      ? planLogWindows(
          Math.max(0, scanCursor - getDepositReconciliationDepth() + 1),
          currentBlock,
          getLogsSpan(externalChainId),
          MAX_WINDOWS_PER_TICK,
        )
      : [];
  const logs: RawDepositLog[] = [];
  for (const [fromBlock, toBlock] of windows) {
    logs.push(
      ...((await getChainLogs(
        externalChainId,
        fromBlock,
        toBlock,
        depositRouters,
        DEPOSIT_EVENT_SIGNATURES,
      )) as RawDepositLog[]),
    );
  }
  const scanTarget = windows.at(-1)?.[1] ?? scanCursor;

  const classified = classifyDepositLogs(logs, externalChainId);
  for (const quarantined of classified.quarantinedLogs) {
    await quarantineDepositLog(
      externalChainId,
      quarantined.log,
      quarantined.error,
    );
  }

  const detectedDeposits = [
    ...classified.standardDeposits,
    ...classified.actionDeposits,
  ];
  const blockNumbers = [
    ...new Set(detectedDeposits.map((deposit) => deposit.externalBlockNumber)),
  ];
  const blockTimestamps = new Map(
    await Promise.all(
      blockNumbers.map(async (blockNumber) => {
        try {
          return [
            blockNumber,
            await getBlockTimestamp(externalChainId, blockNumber),
          ] as const;
        } catch (error) {
          logInfo(
            "AlchemyPolling",
            `Block timestamp unavailable for chain ${externalChainId} block ${blockNumber}; using detection time`,
          );
          return [blockNumber, undefined] as const;
        }
      }),
    ),
  );
  for (const deposit of detectedDeposits) {
    deposit.externalBlockTimestamp =
      blockTimestamps.get(deposit.externalBlockNumber) || deposit.detectedAt;
    const pending = await depositStateService.upsert(deposit);
    if (pending.deposit.detectedAt === deposit.detectedAt) {
      depositMetricsService.observe(
        "detection",
        deposit.detectedAt - deposit.externalBlockTimestamp,
      );
    }
    if (shouldRecordReview(pending, reviewRetryMs)) {
      depositActivity = await recordReviewOnce(pending.deposit) || depositActivity;
      logError("AlchemyPolling", new Error(pending.reviewReason), {
        depositIdentity: depositIdentity(deposit),
      });
    }
  }
  for (const transactionHash of new Set(detectedDeposits.map(deposit => deposit.externalTxHash))) {
    await depositQuarantineService.markRawTransactionReplayed(externalChainId, transactionHash);
  }

  const pending = await depositStateService.list(externalChainId);
  const pendingDeposits = pending.map(({ deposit }) => deposit);
  const routedDeposits = pendingDeposits.filter(
    (deposit) =>
      (deposit as Partial<ActionDepositArgs>).action === AUTO_ROUTE_ACTION,
  );
  const routeAssets =
    routedDeposits.length > 0
      ? await getAssetInfo(
          [...new Set(routedDeposits.map(({ externalToken }) => externalToken))] as NonEmptyArray<string>,
          externalChainId,
        )
      : new Map();
  const custodyAddress = chainInfo.vault || chainInfo.custody;
  if (!custodyAddress) {
    throw new Error(`Custody address not configured for chain ${externalChainId}`);
  }
  const verificationStartedAt = Date.now();
  const verificationResults = await verifyDetectedDepositsBatch(
    pendingDeposits,
    currentBlock,
    custodyAddress,
  );
  if (pendingDeposits.length > 0) {
    depositMetricsService.observe(
      "verification",
      Date.now() - verificationStartedAt,
    );
  }
  for (const deposit of pendingDeposits) {
    const verification = verificationResults.get(depositIdentity(deposit));
    logInfo(
      "AlchemyPolling",
      `Deposit verification exit ${depositIdentity(deposit)} state=${verification?.state || "unknown"}`,
      {
        blockNumber: deposit.externalBlockNumber,
        externalTxHash: deposit.externalTxHash,
      },
    );
    if (!verification || verification.state === "confirming") continue;
    if (
      verification.state === "missing" ||
      verification.state === "relocated"
    ) {
      const updated = await depositStateService.markReceiptMissing(
        deposit,
        getMissingReceiptGraceMs(),
        verification.state === "missing" && verification.error
          ? `External evidence remained unavailable: ${verification.error.message}`
          : undefined,
      );
      if (updated && shouldRecordReview(updated, reviewRetryMs)) {
        depositActivity = await recordReviewOnce(deposit) || depositActivity;
        logError("AlchemyPolling", new Error(updated.reviewReason), {
          depositIdentity: depositIdentity(deposit),
        });
      }
      continue;
    }
    if (verification.state === "invalid") {
      await quarantineDeposit(deposit, verification.error.message);
      await depositStateService.markForReview(
        deposit,
        verification.error.message,
      );
      depositActivity = await recordReviewOnce(deposit) || depositActivity;
      logError("AlchemyPolling", verification.error, {
        depositIdentity: depositIdentity(deposit),
      });
      continue;
    }
    const processingContext = depositProcessingContext(deposit);
    if (!await processingIssueService.due(processingContext)) continue;
    const submissionStartedAt = Date.now();
    let settlementAttempt: { error: Error | null; transactionHash: string | null };
    const actionDeposit = deposit as Partial<ActionDepositArgs>;
    depositMetricsService.recordOperatorSettlementChoice(
      actionDeposit.action === AUTO_ROUTE_ACTION,
    );
    logInfo(
      "AlchemyPolling",
      `Deposit settlement authority trace ${depositIdentity(deposit)}`,
      {
        settlementAuthority: "bridgeOperator",
        stratoRecipient: deposit.stratoRecipient,
        stratoToken: deposit.targetStratoToken,
        externalTokenAmount: deposit.externalTokenAmount,
        action: actionDeposit.action || "0",
        actionToken: actionDeposit.actionToken,
        minFinalOut: actionDeposit.minFinalOut,
      },
    );
    if (actionDeposit.action === AUTO_ROUTE_ACTION) {
      const asset = [...routeAssets.values()].find(
        (candidate) =>
          normalizeAddress(candidate.externalToken) ===
            normalizeAddress(deposit.externalToken) &&
          normalizeAddress(candidate.stratoToken) ===
            normalizeAddress(deposit.targetStratoToken),
      );
      try {
        if (!asset) {
          throw new Error("Bridge route metadata is unavailable");
        }
        const amountIn = await getRoutedDepositAmount(
          deposit,
          asset.externalDecimals,
        );
        const steps = await fetchRouteSteps({
          tokenIn: deposit.targetStratoToken,
          tokenOut: actionDeposit.actionToken!,
          amountIn: amountIn.toString(),
          minFinalOut: actionDeposit.minFinalOut!,
        });
        const routedSettlement = await attemptRoutedSettlementWithFallback(
          { ...deposit, ...actionDeposit, steps } as RouteDepositArgs,
        );
        settlementAttempt = routedSettlement;
        if (routedSettlement.usedFallback) {
          logInfo(
            "AlchemyPolling",
            `Deterministic AUTO_ROUTE settlement failure for ${depositIdentity(deposit)}; used source-token fallback`,
          );
        }
      } catch (error) {
        if (isTransportRouteError(error)) {
          settlementAttempt = { error: error as Error, transactionHash: null };
        } else {
          logInfo(
            "AlchemyPolling",
            `Deterministic AUTO_ROUTE quote failure for ${depositIdentity(deposit)}; using source-token fallback: ${(error as Error).message}`,
          );
          settlementAttempt = await attemptDepositSettlement(deposit);
        }
      }
    } else {
      settlementAttempt = await attemptDepositSettlement(deposit);
    }
    const settlementError = settlementAttempt.error;
    if (settlementError) {
      const issues = await processingIssueService.record(processingContext, settlementError);
      // Operational waits must not turn a valid deposit into a governance review.
      // Custody failures, explicit manual review and unknown failures retain the existing grace path.
      if (issues.every(issue => issue.retryable)) {
        await depositStateService.clearSettlementFailure(deposit);
        continue;
      }
      const failed = await depositStateService.markSettlementFailed(
        deposit,
        settlementError,
        settlementError instanceof SettlementVerifierManualReviewRequired
          ? 0
          : getSettlementRetryGraceMs(),
      );
      if (failed?.transitioned) {
        await quarantineDeposit(deposit, failed.pending.reviewReason!);
        depositActivity = await recordReviewOnce(deposit) || depositActivity;
      }
      continue;
    }
    depositMetricsService.observe(
      "stratoSubmission",
      Date.now() - submissionStartedAt,
    );
    depositMetricsService.observe(
      "completion",
      Date.now() - deposit.externalBlockTimestamp,
    );
    await depositStateService.markSettled(deposit);
    depositActivity ||= settlementAttempt.transactionHash !== null;
    await processingIssueService.resolve(processingContext, "completed");
    logInfo(
      "AlchemyPolling",
      `Deposit settlement exit ${depositIdentity(deposit)} state=settled`,
    );
  }

  const oldestPendingBlock =
    await depositStateService.oldestPendingBlock(externalChainId);
  const oldestQuarantinedBlock =
    await depositQuarantineService.oldestUnresolvedRawBlock(externalChainId);
  const oldestBlockedBlock = [oldestPendingBlock, oldestQuarantinedBlock]
    .filter((block): block is number => block !== undefined)
    .reduce<number | undefined>((oldest, block) => oldest === undefined ? block : Math.min(oldest, block), undefined);
  const cursorTarget = clampCursorToPending(
    scanTarget,
    oldestBlockedBlock,
  );
  await blockTrackingService.recordScanProgress(
    externalChainId,
    scanTarget,
    confirmedHead,
    effectiveOnchainBlock,
  );
  const heartbeatDue = Date.now() - await blockTrackingService.getLastOnchainCursorUpdatedAt(externalChainId) >=
    getBridgeCursorHeartbeatMs();
  if (shouldAdvanceEabCursor(cursorTarget, effectiveOnchainBlock, depositActivity, heartbeatDue)) {
    await blockTrackingService.updateLastProcessedBlockOnBlockchain(externalChainId, cursorTarget);
    await blockTrackingService.recordOnchainCursorUpdate(externalChainId, cursorTarget);
  }
  await depositStateService.pruneSettled(
    externalChainId,
    Math.max(0, cursorTarget - getDepositReconciliationDepth()),
  );
  await syncEabQuarantineIssues(externalChainId);
};

const pollingChains = new Set<number>();
const trailingPolls = new Set<number>();

const pollChainForDeposits = async (chainInfo: ChainInfo): Promise<void> => {
  const chainId = chainInfo.externalChainId;
  if (pollingChains.has(chainId)) {
    trailingPolls.add(chainId);
    return;
  }
  pollingChains.add(chainId);
  const healthOperation = `externalDepositChain:${chainId}`;
  healthMonitor.beginOperation(healthOperation);
  try {
    do {
      trailingPolls.delete(chainId);
      await pollChainForDepositsUnlocked(chainInfo);
    } while (trailingPolls.has(chainId));
  } finally {
    healthMonitor.finishOperation(healthOperation);
    pollingChains.delete(chainId);
    trailingPolls.delete(chainId);
  }
};

const syncRealtimeSubscription = (chainInfo: ChainInfo): void => {
  if ((realtimeRetries.get(chainInfo.externalChainId)?.retryAt || 0) > Date.now()) return;
  const wsUrl = getChainWsRpcUrl(chainInfo.externalChainId);
  if (!wsUrl) return;
  const routers = chainInfo.depositRouters?.length
    ? chainInfo.depositRouters
    : [chainInfo.depositRouter];
  const routerKey = routers.map((router) => router.toLowerCase()).sort().join(",");
  const existing = realtimeProviders.get(chainInfo.externalChainId);
  if (existing?.routerKey === routerKey) return;
  if (existing) {
    realtimeProviders.delete(chainInfo.externalChainId);
    void existing.provider.destroy().catch(() => undefined);
  }

  const provider = new WebSocketProvider(wsUrl);
  const connectedAt = Date.now();
  realtimeProviders.set(chainInfo.externalChainId, { provider, routerKey });
  let disconnected = false;
  const handleDisconnect = () => {
    if (disconnected) return;
    disconnected = true;
    const active = realtimeProviders.get(chainInfo.externalChainId);
    if (active?.provider !== provider) return;
    realtimeProviders.delete(chainInfo.externalChainId);
    void provider.destroy().catch(() => undefined);
    logError(
      "AlchemySubscription",
      new Error(`Deposit WebSocket disconnected on chain ${chainInfo.externalChainId}`),
    );
    const previousDelay = Date.now() - connectedAt >= DEPOSIT_WS_RECONNECT_MAX_MS
      ? 0 : realtimeRetries.get(chainInfo.externalChainId)?.delay || 0;
    const delay = Math.min(Math.max(DEPOSIT_WS_RECONNECT_BASE_MS, previousDelay * 2), DEPOSIT_WS_RECONNECT_MAX_MS);
    realtimeRetries.set(chainInfo.externalChainId, { delay, retryAt: Date.now() + delay });
    setTimeout(() => syncRealtimeSubscription(chainInfo), delay);
  };
  const socket = provider.websocket as any;
  if (typeof socket.on === "function") {
    socket.on("close", handleDisconnect);
    socket.on("error", handleDisconnect);
  } else if (typeof socket.addEventListener === "function") {
    socket.addEventListener("close", handleDisconnect);
    socket.addEventListener("error", handleDisconnect);
  }
  void provider
    .on(
      {
        address: routers,
        topics: [DEPOSIT_EVENT_SIGNATURES],
      },
      () => {
        void pollChainForDeposits(chainInfo).catch((error) =>
          logError("AlchemySubscription", error as Error, {
            externalChainId: chainInfo.externalChainId,
          }),
        );
      },
    )
    .catch(handleDisconnect);
  logInfo(
    "AlchemySubscription",
    `Subscribed to ${routers.length} deposit router(s) on chain ${chainInfo.externalChainId}`,
  );
};

export const reconcileExternalDeposits = async (
  externalChainId: number,
): Promise<void> => {
  const chain = (await getEnabledChains()).get(externalChainId);
  if (!chain) throw new Error(`External chain ${externalChainId} is not enabled`);
  await pollChainForDeposits(chain);
};

export const startMultiChainDepositPolling = () => {
  const interval = config.polling.bridgeInInterval || 100_000;
  const poll = async () => {
    if (!healthMonitor.beginPoll("externalDeposits", interval)) return;
    try {
      const [chains, info] = await Promise.all([getEnabledChains(), getBridgeInfo()]);
      await syncEabQuarantineIssues();
      if (!chains.size) return logInfo("AlchemyPolling", "No enabled chains");
      if (info?.withdrawalsPaused) logInfo("AlchemyPolling", "Withdrawals are paused");
      if (info?.depositsPaused) return logInfo("AlchemyPolling", "Deposits are paused");
      const infos = Array.from(chains.values());
      infos.forEach(syncRealtimeSubscription);
      (await Promise.allSettled(infos.map(pollChainForDeposits)))
        .forEach((result, i) => {
          if (result.status !== "rejected") return;
          healthMonitor.failPoll("externalDeposits");
          logError("AlchemyPolling", result.reason, {
            operation: "pollChainForDeposits",
            chain: infos[i],
          });
        });
    } catch (e) {
      healthMonitor.failPoll("externalDeposits");
      logError("AlchemyPolling", e as Error, { operation: "startMultiChainDepositPolling" });
    } finally {
      healthMonitor.finishPoll("externalDeposits");
    }
  };
  poll();
  setInterval(poll, interval);
};
