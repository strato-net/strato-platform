import { mkdtempSync as issueTempDir, rmSync as removeIssueDir } from "node:fs";
import { tmpdir as issueTmpdir } from "node:os";
import { join as issuePath } from "node:path";
import assert from "node:assert/strict";
import test from "node:test";
import { Interface } from "ethers";
import {
  buildActionDepositBatchArgs,
  classifyDepositLogs,
  RawDepositLog,
} from "../services/depositEventService";
import {
  clampCursorToPending,
  hasReceiptGraceExpired,
  hasSettlementGraceExpired,
  isPendingReorgReplacement,
  resetPendingForRetry,
  shouldRecordReview,
} from "../services/depositStateService";
import { planDepositAuditRanges } from "../services/depositAuditCursor";
import { getExecutableRouteSteps } from "../utils/routeQuoteUtils";
import { RouteAction, RouteQuoteResponse } from "@strato/shared-types";

for (const name of [
  "BA_USERNAME",
  "BA_PASSWORD",
  "CLIENT_SECRET",
  "CLIENT_ID",
  "OPENID_DISCOVERY_URL",
  "EXTERNAL_ASSET_BRIDGE_ADDRESS",
  "PRICE_ORACLE_ADDRESS",
  "SAFE_ADDRESS",
  "SAFE_PROPOSER_ADDRESS",
  "SAFE_PROPOSER_KMS_KEY_ID",
  "SAFE_PROPOSER_KMS_REGION",
  "RELAYER_BA_USERNAME",
  "RELAYER_BA_PASSWORD",
  "RELAYER_CLIENT_ID",
  "RELAYER_CLIENT_SECRET",
  "RELAYER_OPENID_DISCOVERY_URL",
  "TOKEN_ROUTER",
]) {
  process.env[name] ||= "1111111111111111111111111111111111111111";
}
process.env.SENDGRID_API_KEY ||= "SG.test.test";

const CHAIN_ID = 999;

// The config module exits the process on missing variables; satisfy it before importing it
for (const envVar of [
  "BA_USERNAME",
  "BA_PASSWORD",
  "CLIENT_SECRET",
  "CLIENT_ID",
  "OPENID_DISCOVERY_URL",
  "PRICE_ORACLE_ADDRESS",
  "SAFE_ADDRESS",
  "SAFE_PROPOSER_ADDRESS",
  "SAFE_PROPOSER_PRIVATE_KEY",
]) {
  process.env[envVar] = process.env[envVar] || "test";
}
process.env[`CHAIN_${CHAIN_ID}_RPC_URL`] = "http://localhost:1/unused";
process.env[`CHAIN_${CHAIN_ID}_DEPOSIT_CONFIRMATIONS`] = "1";

import { fetch as httpClient } from "../utils/api";
import {
  getChainLogs,
  getDepositAuditLogs,
  getTransactionReceiptsBatch,
} from "../services/rpcService";
import { planLogWindows, shouldAdvanceEabCursor } from "./alchemyPolling";

const stubPost = <T>(handler: (body: any) => any, run: () => Promise<T>) => {
  const original = (httpClient as any).post;
  (httpClient as any).post = async (_url: string, body: any) => handler(body);
  return run().finally(() => {
    (httpClient as any).post = original;
  });
};

const events = new Interface([
  "event DepositRouted(address indexed token, uint256 amount, address indexed sender, address indexed stratoAddress, address targetStratoToken, uint96 depositId)",
  "event DepositRoutedWithAction(address indexed token, uint256 amount, address indexed sender, address indexed stratoAddress, address targetStratoToken, uint96 depositId, uint8 action, address actionToken, uint256 minFinalOut)",
]);

const token = "0x1111111111111111111111111111111111111111";
const sender = "0x2222222222222222222222222222222222222222";
const recipient = "0x3333333333333333333333333333333333333333";
const target = "0x4444444444444444444444444444444444444444";
const metal = "0x5555555555555555555555555555555555555555";

const makeLog = (
  eventName: "DepositRouted" | "DepositRoutedWithAction",
  transactionHash: string,
  depositId = 1,
  action = 2,
): RawDepositLog => {
  const encoded = events.encodeEventLog(
    events.getEvent(eventName)!,
    eventName === "DepositRouted"
      ? [token, 100n, sender, recipient, target, depositId]
      : [token, 100n, sender, recipient, target, depositId, action, metal, 90n],
  );
  return {
    address: "0x6666666666666666666666666666666666666666",
    blockHash: `0x${"ff".repeat(32)}`,
    blockNumber: "0x10",
    data: encoded.data,
    logIndex: "0x0",
    topics: encoded.topics,
    transactionHash,
  };
};

test("classifies standard and action deposits from one log range", () => {
  const standardHash = `0x${"aa".repeat(32)}`;
  const actionHash = `0x${"bb".repeat(32)}`;
  const result = classifyDepositLogs(
    [
      makeLog("DepositRouted", standardHash),
      makeLog("DepositRoutedWithAction", actionHash),
    ],
    1,
  );

  assert.equal(result.standardDeposits.length, 1);
  assert.equal(result.standardDeposits[0].externalTxHash, standardHash);
  assert.equal(result.standardDeposits[0].depositId, "1");
  assert.equal(
    result.standardDeposits[0].depositRouter,
    "0x6666666666666666666666666666666666666666",
  );
  assert.equal(result.actionDeposits.length, 1);
  assert.equal(result.actionDeposits[0].action, "2");
  assert.equal(result.actionDeposits[0].actionToken, metal);
  assert.equal(result.actionDeposits[0].minFinalOut, "90");
});

test("processes multiple deposits from one transaction independently", () => {
  const transactionHash = `0x${"cc".repeat(32)}`;
  const actionLog = makeLog("DepositRoutedWithAction", transactionHash, 2);
  actionLog.logIndex = "0x1";
  const result = classifyDepositLogs(
    [makeLog("DepositRouted", transactionHash), actionLog],
    1,
  );
  assert.equal(result.standardDeposits.length, 1);
  assert.equal(result.actionDeposits.length, 1);
  assert.deepEqual(
    [
      result.standardDeposits[0].depositId,
      result.actionDeposits[0].depositId,
    ],
    ["1", "2"],
  );
});

test("deduplicates exact RPC log repeats", () => {
  const log = makeLog("DepositRouted", `0x${"cd".repeat(32)}`);
  const repeatedLog = { ...log, topics: [...log.topics] };
  const result = classifyDepositLogs([log, repeatedLog], 1);

  assert.equal(result.standardDeposits.length, 1);
  assert.equal(result.actionDeposits.length, 0);
});

test("quarantines a deposit log that cannot be ABI decoded", () => {
  const malformed = makeLog("DepositRoutedWithAction", `0x${"dd".repeat(32)}`);
  malformed.data = "0x";
  const result = classifyDepositLogs([malformed], 1);
  assert.equal(result.actionDeposits.length, 0);
  assert.equal(result.quarantinedLogs.length, 1);
  assert.match(result.quarantinedLogs[0].error, /data|buffer|overflow/i);
});

test("quarantines every deposit log when one event in the transaction is malformed", () => {
  const transactionHash = `0x${"de".repeat(32)}`;
  const valid = makeLog("DepositRouted", transactionHash);
  const malformed = makeLog("DepositRoutedWithAction", transactionHash, 2);
  malformed.logIndex = "0x1";
  malformed.data = "0x";
  const result = classifyDepositLogs([valid, malformed], 1);

  assert.equal(result.standardDeposits.length, 0);
  assert.equal(result.actionDeposits.length, 0);
  assert.equal(result.quarantinedLogs.length, 2);
});

test("quarantines duplicate deposit identities as one transaction", () => {
  const transactionHash = `0x${"df".repeat(32)}`;
  const first = makeLog("DepositRouted", transactionHash, 1);
  const duplicate = makeLog("DepositRouted", transactionHash, 1);
  duplicate.logIndex = "0x1";
  const result = classifyDepositLogs([first, duplicate], 1);

  assert.equal(result.standardDeposits.length, 0);
  assert.equal(result.quarantinedLogs.length, 2);
  assert.match(result.quarantinedLogs[0].error, /Duplicate deposit identity/);
});

test("EAB quarantine journal migrates both record types and preserves replayable reconciliation history", async t => {
  const { promises: fs } = await import("node:fs");
  const { DepositQuarantineService } = await import("../services/depositQuarantineService");
  const directory = issueTempDir(issuePath(issueTmpdir(), "eab-quarantine-"));
  t.after(() => removeIssueDir(directory, { recursive: true, force: true }));
  const file = issuePath(directory, "quarantine.json");
  const legacy = issuePath(directory, "quarantine.jsonl");
  const raw = makeLog("DepositRouted", `0x${"ab".repeat(32)}`, 4);
  const deposit = classifyDepositLogs([makeLog("DepositRouted", `0x${"cd".repeat(32)}`, 5)], CHAIN_ID).standardDeposits[0];
  await fs.writeFile(legacy, [
    JSON.stringify({ quarantinedAt: "2026-01-01T00:00:00Z", externalChainId: CHAIN_ID, reason: "bad log", log: raw }),
    JSON.stringify({ quarantinedAt: "2026-01-02T00:00:00Z", externalChainId: CHAIN_ID, reason: "manual review", deposit }),
    JSON.stringify({ quarantinedAt: "2026-01-03T00:00:00Z", externalChainId: CHAIN_ID, reason: "manual review", deposit: { ...deposit, detectedAt: deposit.detectedAt + 1 } }),
  ].join("\n"));
  const service = new DepositQuarantineService(file, legacy);
  assert.equal((await service.list()).length, 2);
  const [rawRecord] = await service.listRawForRetry(CHAIN_ID);
  assert.equal(await service.oldestUnresolvedRawBlock(CHAIN_ID), Number(BigInt(raw.blockNumber)));
  await service.reconcileRaw(rawRecord.id, " operator ", " reviewed junk ", 10);
  assert.equal(await service.oldestUnresolvedRawBlock(CHAIN_ID), undefined);
  assert.equal((await service.listRawForRetry(CHAIN_ID)).length, 1,
    "reconciliation releases clamping without disabling replay");
  await service.markRawTransactionReplayed(CHAIN_ID, raw.transactionHash);
  assert.equal((await service.listRawForRetry(CHAIN_ID)).length, 0);
  await service.markDepositReviewHandoff(deposit);
  await service.markDepositReviewHandoff(deposit);
  const records = await service.list();
  assert.ok(records.find(record => record.type === "deposit")?.history.some(status => status.status === "review_handoff"));
  const persisted = JSON.parse(await fs.readFile(file, "utf8"));
  assert.equal(persisted[rawRecord.id].history.length, 3);
  assert.equal(persisted[rawRecord.id].history[1].actor, "operator");
  assert.equal(persisted[rawRecord.id].history[1].reason, "reviewed junk");
  assert.equal(persisted[records.find(record => record.type === "deposit")!.id].history.length, 2);
});

test("EAB quarantine retries do not relog raw entries or reject reused parsed identities", async t => {
  const logger = await import("../utils/logger");
  const { DepositQuarantineService } = await import("../services/depositQuarantineService");
  const directory = issueTempDir(issuePath(issueTmpdir(), "eab-quarantine-retry-"));
  t.after(() => removeIssueDir(directory, { recursive: true, force: true }));
  let errors = 0;
  t.mock.method(logger, "logError", () => { errors += 1; });
  const service = new DepositQuarantineService(
    issuePath(directory, "quarantine.json"),
    issuePath(directory, "missing.jsonl"),
  );
  const raw = makeLog("DepositRouted", `0x${"ef".repeat(32)}`, 8);
  await service.quarantineLog(CHAIN_ID, raw, "cannot parse");
  await service.quarantineLog(CHAIN_ID, raw, "cannot parse");
  assert.equal(errors, 1, "an existing raw quarantine must not emit another error");

  const deposit = classifyDepositLogs([makeLog("DepositRouted", `0x${"fa".repeat(32)}`, 9)], CHAIN_ID).standardDeposits[0];
  await service.quarantineDeposit(deposit, "first failure");
  await service.quarantineDeposit({ ...deposit, detectedAt: deposit.detectedAt + 1 }, "reused identity");
  await service.quarantineDeposit({ ...deposit, detectedAt: deposit.detectedAt + 1 }, "reused identity");
  const parsed = (await service.list()).find(record => record.type === "deposit");
  assert.equal(parsed?.type === "deposit" && parsed.deposit.detectedAt, deposit.detectedAt);
  assert.equal(errors, 2, "conflicting parsed evidence is logged without replacing the first record");
});

test("EAB local block journal migrates numeric cursors and serializes atomic updates", async t => {
  const { promises: fs } = await import("node:fs");
  const { BlockTrackingService } = await import("../services/blockTrackingService");
  const directory = issueTempDir(issuePath(issueTmpdir(), "eab-blocks-"));
  t.after(() => removeIssueDir(directory, { recursive: true, force: true }));
  const file = issuePath(directory, "blocks.json");
  await fs.writeFile(file, '{"1":10}');
  const service = new BlockTrackingService(file);
  assert.equal(await service.getLastProcessedBlock(1), 10);
  await Promise.all([
    service.updateLastProcessedBlockLocally(1, 20),
    service.updateLastProcessedBlockLocally(2, 30),
  ]);
  await service.recordScanProgress(1, 25, 40, 12, 90);
  await service.recordOnchainCursorUpdate(1, 15, 100);
  const restarted = new BlockTrackingService(file);
  assert.equal(await restarted.getLastProcessedBlock(1), 25);
  assert.equal(await restarted.getLastProcessedBlock(2), 30);
  assert.equal(await restarted.getEffectiveOnchainBlock(1, 12), 15);
  assert.equal(await restarted.getLastOnchainCursorUpdatedAt(1), 100);
  assert.deepEqual(await restarted.getHealth().then(health => ({
    localBlock: health["1"].localBlock,
    onchainBlock: health["1"].onchainBlock,
    confirmedHead: health["1"].confirmedHead,
    forwardLag: health["1"].forwardLag,
    caughtUp: health["1"].caughtUp,
  })), { localBlock: 25, onchainBlock: 15, confirmedHead: 40, forwardLag: 15, caughtUp: false });
  await fs.writeFile(file, "{broken");
  await assert.rejects(new BlockTrackingService(file).getLastProcessedBlock(1));
});

test("preserves every action field in batch arguments", () => {
  const actionDeposit = classifyDepositLogs(
    [makeLog("DepositRoutedWithAction", `0x${"ee".repeat(32)}`)],
    1,
  ).actionDeposits[0];
  const args = buildActionDepositBatchArgs([actionDeposit]);

  assert.deepEqual(args.actions, ["2"]);
  assert.deepEqual(args.depositIds, ["1"]);
  assert.deepEqual(args.actionTokens, [metal]);
  assert.deepEqual(args.minFinalOuts, ["90"]);
});

test("carries event intent through quote steps into routed settlement", async () => {
  const actionDeposit = classifyDepositLogs(
    [makeLog("DepositRoutedWithAction", `0x${"ef".repeat(32)}`, 1, 4)],
    1,
  ).actionDeposits[0];
  const quote: RouteQuoteResponse = {
    tokenIn: target,
    tokenOut: metal,
    amountIn: "100",
    amountOut: "95",
    minFinalOut: "90",
    slippageBps: 0,
    deadline: 1,
    steps: [
      {
        action: RouteAction.FORGE,
        target: "0x7777777777777777777777777777777777777777",
        tokenIn: target,
        tokenOut: metal,
        minAmountOut: "95",
        parameter1: "0",
        parameter2: "0",
        direction: false,
        factoryPoolIndex: "0",
        amountIn: "100",
        amountOut: "95",
        feeAmount: "5",
        feeBps: 500,
        priceImpact: 0,
        label: "Forge",
      },
    ],
  };
  const steps = getExecutableRouteSteps(
    quote,
    actionDeposit.targetStratoToken,
    actionDeposit.actionToken,
    actionDeposit.minFinalOut,
  );
  const { attemptDepositSettlement } = await import("./alchemyPolling");

  const result = await attemptDepositSettlement(
    { ...actionDeposit, steps },
    async (deposit) => {
      assert.equal(deposit.action, "4");
      assert.equal(deposit.minFinalOut, "90");
      assert.equal(deposit.steps[0].minAmountOut, "90");
      return "0xsettled";
    },
  );
  assert.equal(result.error, null);
  assert.equal(result.transactionHash, "0xsettled");
});

test("falls back only after a deterministic routed settlement failure", async () => {
  const { attemptRoutedSettlementWithFallback } = await import(
    "./alchemyPolling"
  );
  const deposit = {} as any;
  let fallbackCalls = 0;
  const deterministic = await attemptRoutedSettlementWithFallback(
    deposit,
    async () => {
      throw new Error("TR: step slippage");
    },
    async () => {
      fallbackCalls += 1;
      return "0xfallback";
    },
  );
  assert.equal(deterministic.error, null);
  assert.equal(deterministic.transactionHash, "0xfallback");
  assert.equal(deterministic.usedFallback, true);
  assert.equal(fallbackCalls, 1);

  const transport = await attemptRoutedSettlementWithFallback(
    deposit,
    async () => {
      throw new Error("Request timeout");
    },
    async () => {
      fallbackCalls += 1;
      return "0xunsafe";
    },
  );
  assert.match(transport.error?.message || "", /timeout/i);
  assert.equal(transport.transactionHash, null);
  assert.equal(transport.usedFallback, false);
  assert.equal(fallbackCalls, 1);
});

test("keeps missing route dependencies and STRATO serialization errors retryable", async () => {
  const { attemptRoutedSettlementWithFallback } = await import("./alchemyPolling");
  const { isTransportRouteError } = await import("../utils/routeFailure");
  for (const message of [
    "Bridge route metadata is unavailable",
    "Forge oracle price is unavailable",
    "STRATO_APP_API_URL is not configured",
    "argValueToValue: Expected TypeEnum to be a string",
    "parse error: call arguments: expecting hexadecimal digit",
  ]) {
    const error = new Error(message);
    assert.equal(isTransportRouteError(error), true);
    const result = await attemptRoutedSettlementWithFallback({} as any,
      async () => { throw error; },
      async () => { assert.fail("An unavailable dependency must not trigger fallback"); });
    assert.equal(result.error, error);
    assert.equal(result.usedFallback, false);
  }
});

test("applies rebase only when the exact route requires it", async () => {
  const [{ getRoutedDepositAmount }, { getRouteRebaseKey }] = await Promise.all([
    import("./alchemyPolling"),
    import("../services/cirrusService"),
  ]);
  const deposit = classifyDepositLogs(
    [makeLog("DepositRouted", `0x${"ab".repeat(32)}`)],
    1,
  ).standardDeposits[0];
  const ordinaryDeposit = {
    ...deposit,
    externalToken: "0x7777777777777777777777777777777777777777",
    externalTokenAmount: "100",
  };
  const requiredRoutes = new Set([
    getRouteRebaseKey(
      deposit.externalToken,
      deposit.externalChainId,
      deposit.targetStratoToken,
    ),
  ]);

  const rebasedAmount = await getRoutedDepositAmount(
    deposit,
    18,
    async () => requiredRoutes,
    async () =>
      new Map([
        [
          deposit.targetStratoToken.replace(/^0x/, "").toLowerCase(),
          2n * 10n ** 18n,
        ],
      ]),
  );
  const ordinaryAmount = await getRoutedDepositAmount(
    ordinaryDeposit,
    18,
    async () => requiredRoutes,
    async () => new Map(),
  );

  assert.equal(rebasedAmount, 50n);
  assert.equal(ordinaryAmount, 100n);
  assert.equal(deposit.externalTokenAmount, "100");
  assert.equal(ordinaryDeposit.externalTokenAmount, "100");
  await assert.rejects(
    () =>
      getRoutedDepositAmount(
        { ...deposit, externalTokenAmount: "100" },
        18,
        async () => requiredRoutes,
        async () => new Map(),
      ),
    /Rebase factor unavailable/,
  );
});

test("uses elapsed time rather than poll count for missing receipt review", () => {
  assert.equal(hasReceiptGraceExpired(1_000, 300_000, 299_999), false);
  assert.equal(hasReceiptGraceExpired(1_000, 300_000, 301_000), true);
});

test("quarantines settlement failures only after elapsed retry grace", () => {
  assert.equal(hasSettlementGraceExpired(1_000, 900_000, 900_999), false);
  assert.equal(hasSettlementGraceExpired(1_000, 900_000, 901_000), true);
});

test("does not resubmit a review already recorded on STRATO", () => {
  assert.equal(
    shouldRecordReview({
      deposit: {} as any,
      status: "review",
      reviewReason: "RPC conflict",
      reviewRecordedOnchain: true,
    }),
    false,
  );
  assert.equal(
    shouldRecordReview({
      deposit: {} as any,
      status: "review",
      reviewReason: "RPC conflict",
      reviewRecordLastAttemptAt: 1_000,
    }, 60_000, 60_999),
    false,
  );
  assert.equal(
    shouldRecordReview({
      deposit: {} as any,
      status: "review",
      reviewReason: "RPC conflict",
      reviewRecordLastAttemptAt: 1_000,
    }, 60_000, 61_000),
    true,
  );
});

test("clamps the cursor behind the oldest unsettled deposit", () => {
  assert.equal(clampCursorToPending(200, 150), 149);
  assert.equal(clampCursorToPending(200), 200);
});

test("replaces a reverted pending observation when its deposit ID is reused", () => {
  const oldDeposit = classifyDepositLogs(
    [makeLog("DepositRouted", `0x${"12".repeat(32)}`)],
    1,
  ).standardDeposits[0];
  const replacement = classifyDepositLogs(
    [makeLog("DepositRouted", `0x${"34".repeat(32)}`)],
    1,
  ).standardDeposits[0];
  replacement.externalBlockHash = `0x${"ab".repeat(32)}`;

  assert.equal(
    isPendingReorgReplacement(
      { deposit: oldDeposit, status: "pending" },
      replacement,
    ),
    true,
  );
});

test("resets reviewed local state after owner reuse authorization", () => {
  const deposit = classifyDepositLogs(
    [makeLog("DepositRouted", `0x${"56".repeat(32)}`)],
    1,
  ).standardDeposits[0];
  const pending = {
    deposit,
    status: "review" as const,
    reviewReason: "External receipt remained unavailable",
    reviewRecordedOnchain: true,
    reviewRecordLastAttemptAt: 1,
    settlementFirstFailedAt: 1,
  };

  resetPendingForRetry(pending, 500);

  assert.equal(pending.status, "pending");
  assert.equal(pending.reviewReason, undefined);
  assert.equal(pending.reviewRecordedOnchain, undefined);
  assert.equal(pending.reviewRecordLastAttemptAt, undefined);
  assert.equal(pending.settlementFirstFailedAt, undefined);
  assert.equal(pending.deposit.detectedAt, 500);
});

test("getChainLogs throws on a JSON-RPC error returned with HTTP 200", async () => {
  for (const code of [-32602, -32005]) {
    await stubPost(
      () => ({ jsonrpc: "2.0", id: 1, error: { code, message: "nope" } }),
      async () => {
        await assert.rejects(
          () => getChainLogs(CHAIN_ID, 1, 2, "0x00", ["0x00"]),
          new RegExp(`eth_getLogs failed on chain ${CHAIN_ID}.*${code}`),
        );
      },
    );
  }

  await stubPost(
    () => ({ jsonrpc: "2.0", id: 1, result: [] }),
    async () => {
      assert.deepEqual(await getChainLogs(CHAIN_ID, 1, 2, "0x00", ["0x00"]), []);
    },
  );
});

test("splits a catch-up range into windows below the getLogs cap", () => {
  const windows = planLogWindows(1, 5000, 800, 30);

  assert.equal(windows.length, 7);
  assert.deepEqual(windows[0], [1, 800]);
  assert.deepEqual(windows[6], [4801, 5000]);
  windows.slice(1).forEach(([from], i) => assert.equal(from, windows[i][1] + 1));

  // A gap wider than the per-tick cap is drained across ticks, never in one range
  const capped = planLogWindows(1, 1_000_000, 800, 30);
  assert.equal(capped.length, 30);
  assert.deepEqual(capped[29], [23_201, 24_000]);
});

test("throttles EAB cursor writes to activity or heartbeat and skips no-op targets", () => {
  assert.equal(shouldAdvanceEabCursor(101, 100, false, false), false);
  assert.equal(shouldAdvanceEabCursor(101, 100, true, false), true);
  assert.equal(shouldAdvanceEabCursor(101, 100, false, true), true);
  assert.equal(shouldAdvanceEabCursor(100, 100, true, true), false);
});

test("deposit audit discovers a log returned by either configured RPC", async () => {
  const original = process.env[`CHAIN_${CHAIN_ID}_VERIFICATION_RPC_URLS`];
  process.env[`CHAIN_${CHAIN_ID}_VERIFICATION_RPC_URLS`] = "http://localhost:2/unused";
  let calls = 0;
  try {
    const log = makeLog("DepositRouted", `0x${"ab".repeat(32)}`);
    const result = await stubPost(
      () => ({ jsonrpc: "2.0", id: 1, result: calls++ === 0 ? [] : [log] }),
      () => getDepositAuditLogs(CHAIN_ID, 1, 20, [log.address], [log.topics[0]]),
    );
    assert.equal(result.length, 1);
    assert.equal(result[0].transactionHash, log.transactionHash);
  } finally {
    if (original === undefined) delete process.env[`CHAIN_${CHAIN_ID}_VERIFICATION_RPC_URLS`];
    else process.env[`CHAIN_${CHAIN_ID}_VERIFICATION_RPC_URLS`] = original;
  }
});

test("keeps JSON-RPC batches within the 20-call submission limit", async () => {
  const txHashes = Array.from({ length: 21 }, (_, i) => `0x${String(i).padStart(64, "0")}`);
  const batchSizes: number[] = [];

  const receipts = await stubPost(
    (body: any[]) => {
      batchSizes.push(body.length);
      return body.map((call) => ({ id: call.id, result: { transactionHash: call.params[0] } }));
    },
    () => getTransactionReceiptsBatch(CHAIN_ID, txHashes),
  );

  assert.deepEqual(batchSizes, [20, 1]);
  assert.equal(receipts.size, 21);
  txHashes.forEach((txHash) =>
    assert.equal(receipts.get(txHash)?.transactionHash, txHash),
  );
});

test("receipt batches expose RPC failures but preserve explicit null results", async () => {
  const txHash = `0x${"ab".repeat(32)}`;
  await stubPost(
    () => [{ id: 1, result: null }],
    async () => assert.equal((await getTransactionReceiptsBatch(CHAIN_ID, [txHash])).size, 0),
  );
  await stubPost(
    () => [{ id: 1, error: { code: -32005, message: "provider unavailable" } }],
    async () => assert.rejects(
      getTransactionReceiptsBatch(CHAIN_ID, [txHash]),
      new RegExp(`Receipt RPC failed on chain ${CHAIN_ID}.*-32005`),
    ),
  );
  await stubPost(
    () => ({ error: { code: -32600, message: "invalid request" } }),
    async () => assert.rejects(
      getTransactionReceiptsBatch(CHAIN_ID, [txHash]),
      new RegExp(`Receipt RPC failed on chain ${CHAIN_ID}.*-32600`),
    ),
  );
  for (const malformed of [{}, [], [{ id: 1 }], [{ id: 2, result: null }], [{ id: 1, result: null }, { id: 1, result: null }]]) {
    await stubPost(
      () => malformed,
      async () => assert.rejects(getTransactionReceiptsBatch(CHAIN_ID, [txHash]), /malformed batch/,
        "a reply that does not answer the request is a failed read, not a missing receipt"),
    );
  }
});

test("records an expired trace failure for review and settles the next deposit in the same pass", async (t) => {
  const rpc = await import("../services/rpcService");
  const cirrus = await import("../services/cirrusService");
  const recovery = await import("../services/depositRecoveryService");
  const verification = await import("../services/verificationService");
  const bridge = await import("../services/bridgeService");
  const { depositStateService: state } = await import("../services/depositStateService");
  const { blockTrackingService: blocks } = await import("../services/blockTrackingService");
  const { depositQuarantineService: quarantine } = await import("../services/depositQuarantineService");
  const { getMissingReceiptGraceMs } = await import("../config");
  const { reconcileExternalDeposits } = await import("./alchemyPolling");
  const deposits = classifyDepositLogs([
    makeLog("DepositRouted", `0x${"aa".repeat(32)}`, 1),
    makeLog("DepositRouted", `0x${"bb".repeat(32)}`, 2),
  ], CHAIN_ID).standardDeposits;
  deposits[0].externalToken = "0x0000000000000000000000000000000000000000";
  const [untraceable, healthy] = deposits;
  const error = new Error("Trace RPC disagreement");
  const effects: string[] = [];
  let cursorWrites = 0;
  t.mock.method(cirrus, "getEnabledChains", async () => new Map([[CHAIN_ID, {
    externalChainId: CHAIN_ID, depositRouter: untraceable.depositRouter,
    lastProcessedBlock: 15, enabled: true, chainName: "test", custody: recipient,
  }]]));
  t.mock.method(recovery, "reconcileRecordedDepositReviews", async () => undefined);
  t.mock.method(blocks, "getEffectiveLastProcessedBlock", async () => 15);
  t.mock.method(blocks, "getEffectiveOnchainBlock", async () => 15);
  t.mock.method(blocks, "getLastProcessedBlock", async () => 15);
  t.mock.method(blocks, "recordScanProgress", async () => undefined);
  t.mock.method(blocks, "getLastOnchainCursorUpdatedAt", async () => Date.now());
  t.mock.method(blocks, "updateLastProcessedBlockOnBlockchain", async () => { cursorWrites += 1; });
  t.mock.method(blocks, "recordOnchainCursorUpdate", async () => undefined);
  t.mock.method(quarantine, "listRawForRetry", async () => []);
  t.mock.method(quarantine, "oldestUnresolvedRawBlock", async () => undefined);
  t.mock.method(quarantine, "markRawTransactionReplayed", async () => undefined);
  t.mock.method(quarantine, "markDepositReviewHandoff", async () => undefined);
  t.mock.method(quarantine, "list", async () => []);
  t.mock.method(rpc, "getCurrentBlockNumber", async () => 100);
  t.mock.method(rpc, "getChainLogs", async () => []);
  t.mock.method(state, "listReviews", async () => []);
  t.mock.method(state, "list", async () => deposits.map((deposit) => ({ deposit, status: "pending" as const })));
  t.mock.method(state, "oldestPendingBlock", async () => undefined);
  t.mock.method(state, "pruneSettled", async () => undefined);
  t.mock.method(verification, "verifyDetectedDepositsBatch", async () => new Map([
    [verification.depositIdentity(untraceable), { state: "missing" as const, error }],
    [verification.depositIdentity(healthy), { state: "verified" as const }],
  ]));
  t.mock.method(state, "markReceiptMissing", async (deposit, graceMs, reason) => {
    assert.equal(deposit, untraceable);
    assert.equal(graceMs, getMissingReceiptGraceMs());
    assert.equal(reason, `External evidence remained unavailable: ${error.message}`);
    return { deposit, status: "review" as const, reviewReason: reason };
  });
  t.mock.method(state, "markReviewAttempted", async () => undefined);
  t.mock.method(state, "markReviewRecorded", async () => undefined);
  t.mock.method(state, "markSettled", async (deposit) => { assert.equal(deposit, healthy); });
  t.mock.method(bridge, "recordDepositForReview", async (deposit) => {
    assert.equal(deposit, untraceable);
    effects.push("review");
    return null;
  });
  t.mock.method(bridge, "settleDeposit", async (deposit) => {
    assert.equal(deposit, healthy);
    effects.push("settle");
    return null;
  });
  await reconcileExternalDeposits(CHAIN_ID);
  assert.deepEqual(effects, ["review", "settle"]);
  assert.equal(cursorWrites, 0, "null settlement/review results must not count rediscovered deposits as activity");
});

test("EAB scanning advances locally while blocked evidence clamps only the on-chain cursor", async t => {
  const rpc = await import("../services/rpcService");
  const cirrus = await import("../services/cirrusService");
  const recovery = await import("../services/depositRecoveryService");
  const { processingIssueService } = await import("../services/processingIssueService");
  const auditCursor = await import("../services/depositAuditCursor");
  const { depositStateService: state } = await import("../services/depositStateService");
  const { blockTrackingService: blocks } = await import("../services/blockTrackingService");
  const { depositQuarantineService: quarantine } = await import("../services/depositQuarantineService");
  const { reconcileExternalDeposits, syncEabQuarantineIssues } = await import("./alchemyPolling");
  const log = makeLog("DepositRouted", `0x${"de".repeat(32)}`, 7);
  const deposit = classifyDepositLogs([log], CHAIN_ID).standardDeposits[0];
  const effects: string[] = [];
  const ranges: number[][] = [];
  let pruneBefore = -1;
  const priorConfirmations = process.env[`CHAIN_${CHAIN_ID}_DEPOSIT_CONFIRMATIONS`];
  process.env[`CHAIN_${CHAIN_ID}_DEPOSIT_CONFIRMATIONS`] = "1";
  t.after(() => {
    if (priorConfirmations === undefined) delete process.env[`CHAIN_${CHAIN_ID}_DEPOSIT_CONFIRMATIONS`];
    else process.env[`CHAIN_${CHAIN_ID}_DEPOSIT_CONFIRMATIONS`] = priorConfirmations;
  });
  t.mock.method(cirrus, "getEnabledChains", async () => new Map([[CHAIN_ID, {
    externalChainId: CHAIN_ID, depositRouter: deposit.depositRouter,
    lastProcessedBlock: 1, enabled: true, chainName: "test", custody: recipient,
  }]]));
  t.mock.method(recovery, "reconcileRecordedDepositReviews", async () => undefined);
  t.mock.method(auditCursor.depositAuditCursor, "get", async () => undefined);
  t.mock.method(auditCursor.depositAuditCursor, "set", async () => undefined);
  t.mock.method(blocks, "getEffectiveLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "getEffectiveOnchainBlock", async () => 1);
  t.mock.method(blocks, "getLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "getLastOnchainCursorUpdatedAt", async () => 0);
  t.mock.method(blocks, "recordScanProgress", async (_chain, block) => {
    assert.equal(block, 3_000);
    effects.push("local");
  });
  t.mock.method(blocks, "updateLastProcessedBlockOnBlockchain", async (_chain, block) => {
    assert.equal(block, 49);
    effects.push("onchain");
  });
  t.mock.method(blocks, "recordOnchainCursorUpdate", async (_chain, block) => {
    assert.equal(block, 49);
    effects.push("onchain-record");
  });
  t.mock.method(quarantine, "listRawForRetry", async () => [{ log }] as any);
  t.mock.method(quarantine, "markRawTransactionReplayed", async () => {
    effects.push("retry-durable");
  });
  t.mock.method(quarantine, "oldestUnresolvedRawBlock", async () => 60);
  t.mock.method(quarantine, "markDepositReviewHandoff", async () => undefined);
  t.mock.method(quarantine, "list", async () => [{
    id: `raw:${CHAIN_ID}:${log.transactionHash.slice(2)}:0`,
    type: "raw" as const,
    externalChainId: CHAIN_ID,
    block: 60,
    firstSeenAt: Date.now(),
    reason: "cannot parse",
    log,
    history: [{ id: "initial", status: "quarantined" as const, at: Date.now(), reason: "cannot parse" }],
  }]);
  t.mock.method(rpc, "getCurrentBlockNumber", async () => 3_000);
  t.mock.method(rpc, "getDepositAuditLogs", async () => []);
  t.mock.method(rpc, "getChainLogs", async (_chain, from, to) => {
    ranges.push([from, to]);
    return [];
  });
  t.mock.method(rpc, "getBlockTimestamp", async () => Date.now());
  t.mock.method(state, "listReviews", async () => []);
  t.mock.method(state, "upsert", async incoming => ({ deposit: incoming, status: "pending" as const }));
  t.mock.method(state, "list", async () => []);
  t.mock.method(state, "oldestPendingBlock", async () => 50);
  t.mock.method(state, "pruneSettled", async (_chain, block) => { pruneBefore = block; });

  await syncEabQuarantineIssues();
  await reconcileExternalDeposits(CHAIN_ID);

  assert.equal(ranges[0][0], 37, "pending evidence must not rewind the local discovery scan");
  assert.deepEqual(effects, ["retry-durable", "local", "onchain", "onchain-record"]);
  assert.equal(pruneBefore, 0, "pruning follows the calculated safe target, not the local scan target");
  const issues = await processingIssueService.list("active", 0, 10);
  assert.equal(issues.total, 1,
    "unresolved EAB quarantine raises a durable processing issue");
  assert.equal(issues.items[0].context.chainId, String(CHAIN_ID));
  assert.equal(issues.items[0].issues[0].code, "QUARANTINE_REVIEW");
});

test("confirmation policy fails closed after runtime environment changes", async (t) => {
  const { getDepositConfirmationPolicy } = await import("../config");
  const keys = ["CHAIN_999999_DEPOSIT_CONFIRMATIONS", "DEPOSIT_CONFIRMATIONS"];
  const prior = keys.map(key => process.env[key]);
  t.after(() => keys.forEach((key, i) => { if (prior[i] === undefined) delete process.env[key]; else process.env[key] = prior[i]; }));
  delete process.env.DEPOSIT_CONFIRMATIONS;
  for (const value of [undefined, "0", "-1", "1.5", "bad"]) {
    if (value === undefined) delete process.env[keys[0]]; else process.env[keys[0]] = value;
    assert.throws(() => getDepositConfirmationPolicy(999999), /Invalid deposit confirmation/);
  }
  process.env[keys[0]] = "12";
  assert.equal(getDepositConfirmationPolicy(999999), 12);
  delete process.env[keys[0]];
  process.env.DEPOSIT_CONFIRMATIONS = "8";
  assert.equal(getDepositConfirmationPolicy(999999), 8);
});

test("deposit reconciliation depth rejects values that can skip or disable scanning", async (t) => {
  const { getDepositReconciliationDepth } = await import("../config");
  const prior = process.env.DEPOSIT_RECONCILIATION_BLOCKS;
  t.after(() => {
    if (prior === undefined) delete process.env.DEPOSIT_RECONCILIATION_BLOCKS;
    else process.env.DEPOSIT_RECONCILIATION_BLOCKS = prior;
  });
  for (const value of ["0", "-1", "1.5", "bad", "2000"]) {
    process.env.DEPOSIT_RECONCILIATION_BLOCKS = value;
    assert.throws(() => getDepositReconciliationDepth(), /must be an integer between 1 and 1999/);
  }
  process.env.DEPOSIT_RECONCILIATION_BLOCKS = "64";
  assert.equal(getDepositReconciliationDepth(), 64);
});

test("WebSocket reconnect backs off and periodic polls cannot bypass the delay", async () => {
  const fs = await import("node:fs");
  const vm = await import("node:vm");
  const ts = await import("typescript");
  const source = fs.readFileSync("src/polling/alchemyPolling.ts", "utf8");
  const start = source.indexOf("const syncRealtimeSubscription =");
  const end = source.indexOf("export const reconcileExternalDeposits", start);
  const code = source.slice(start, end).replace("const syncRealtimeSubscription =", "exports.sync =");
  let now = 0;
  const providers: any[] = [], timers: { fn: () => void; delay: number }[] = [];
  const exports: any = {};
  class Provider {
    handlers: Record<string, () => void> = {};
    websocket = { on: (name: string, fn: () => void) => { this.handlers[name] = fn; } };
    constructor() { providers.push(this); }
    async destroy() {}
    async on() {}
  }
  const context: any = { exports, WebSocketProvider: Provider, Date: { now: () => now },
    getChainWsRpcUrl: () => "wss://test", realtimeProviders: new Map(), realtimeRetries: new Map(),
    DEPOSIT_WS_RECONNECT_BASE_MS: 1000, DEPOSIT_WS_RECONNECT_MAX_MS: 60000,
    DEPOSIT_EVENT_SIGNATURES: [], logInfo: () => {}, logError: () => {},
    setTimeout: (fn: () => void, delay: number) => timers.push({ fn, delay }) };
  vm.runInNewContext(ts.transpileModule(code, { compilerOptions: { target: ts.ScriptTarget.ES2020 } }).outputText, context);
  context.syncRealtimeSubscription = exports.sync;
  const chain = { externalChainId: 1, depositRouter: "router" };
  exports.sync(chain);
  for (const expected of [1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000]) {
    providers.at(-1).handlers.close();
    providers.at(-1).handlers.error();
    assert.equal(timers.length, 1, "close/error must schedule only one retry");
    const timer = timers.shift()!;
    assert.equal(timer.delay, expected);
    const count = providers.length;
    exports.sync(chain);
    assert.equal(providers.length, count);
    now += expected;
    timer.fn();
    assert.equal(providers.length, count + 1);
  }
  now += 60000;
  providers.at(-1).handlers.close();
  assert.equal(timers[0].delay, 1000, "a stable connection resets the backoff");
});

test("approved reviews settle automatically, isolate failures, and respect retry backoff", async t => {
  const cirrus = await import("../services/cirrusService");
  const rpc = await import("../services/rpcService");
  const bridge = await import("../services/bridgeService");
  const recovery = await import("../services/depositRecoveryService");
  const { depositStateService: state } = await import("../services/depositStateService");
  const { blockTrackingService: blocks } = await import("../services/blockTrackingService");
  const { depositQuarantineService: quarantine } = await import("../services/depositQuarantineService");
  const { reconcileExternalDeposits } = await import("./alchemyPolling");
  const logger = await import("../utils/logger");
  const deposits = classifyDepositLogs([1, 2, 3].map(id => makeLog("DepositRouted", `0x${String(id).repeat(64)}`, id)), CHAIN_ID).standardDeposits;
  t.mock.method(cirrus, "getEnabledChains", async () => new Map([[CHAIN_ID, { externalChainId: CHAIN_ID,
    depositRouter: deposits[0].depositRouter, lastProcessedBlock: 100, enabled: true, chainName: "test", custody: recipient }]]));
  t.mock.method(cirrus, "getDepositReviewApprovals", async () => new Set(deposits.slice(0, 2).map(d => `${d.depositRouter.replace(/^0x/, "")}:${d.depositId}`)));
  t.mock.method(recovery, "reconcileRecordedDepositReviews", async () => undefined);
  t.mock.method(state, "listReviews", async () => deposits.map(deposit => ({ deposit, status: "review" as const, reviewRecordedOnchain: true })));
  t.mock.method(state, "list", async () => []);
  t.mock.method(state, "oldestPendingBlock", async () => undefined);
  t.mock.method(state, "pruneSettled", async () => undefined);
  t.mock.method(blocks, "getEffectiveLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "getEffectiveOnchainBlock", async () => 100);
  t.mock.method(blocks, "getLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "recordScanProgress", async () => undefined);
  t.mock.method(blocks, "getLastOnchainCursorUpdatedAt", async () => Date.now());
  t.mock.method(quarantine, "listRawForRetry", async () => []);
  t.mock.method(quarantine, "oldestUnresolvedRawBlock", async () => undefined);
  t.mock.method(quarantine, "markDepositReviewHandoff", async () => undefined);
  t.mock.method(quarantine, "list", async () => []);
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getCurrentBlockNumber", async () => 100);
  t.mock.method(logger, "logError", () => {});
  const calls: string[] = [];
  t.mock.method(bridge, "confirmReviewedDeposit", async (_chain, _router, id) => {
    calls.push(id);
    if (calls.length === 1) throw new Error("Verifier unavailable");
    return "hash";
  });
  await reconcileExternalDeposits(CHAIN_ID);
  await reconcileExternalDeposits(CHAIN_ID);
  assert.deepEqual(calls, ["1", "2", "2"]);
  const now = Date.now();
  t.mock.method(Date, "now", () => now + 5 * 60_000);
  await reconcileExternalDeposits(CHAIN_ID);
  assert.deepEqual(calls, ["1", "2", "2", "1", "2"]);
});

test("operational settlement failures do not promote deposits to review; evidence failures still do", async t => {
  const cirrus = await import("../services/cirrusService");
  const rpc = await import("../services/rpcService");
  const bridge = await import("../services/bridgeService");
  const recovery = await import("../services/depositRecoveryService");
  const verification = await import("../services/verificationService");
  const { processingIssue } = await import("../utils/processingIssues");
  const { depositStateService: state } = await import("../services/depositStateService");
  const { blockTrackingService: blocks } = await import("../services/blockTrackingService");
  const { depositQuarantineService: quarantine } = await import("../services/depositQuarantineService");
  const { reconcileExternalDeposits } = await import("./alchemyPolling");
  const deposits = classifyDepositLogs([1, 2, 3, 4].map(id => makeLog("DepositRouted", `0x${String(id).repeat(64)}`, id)), CHAIN_ID).standardDeposits;
  t.mock.method(cirrus, "getEnabledChains", async () => new Map([[CHAIN_ID, { externalChainId: CHAIN_ID,
    depositRouter: deposits[0].depositRouter, lastProcessedBlock: 100, enabled: true, chainName: "test", custody: recipient }]]));
  t.mock.method(cirrus, "getAssetInfo", async () => []);
  t.mock.method(cirrus, "getMintPolicyDiagnostics", async () => ({}));
  t.mock.method(cirrus, "getDepositSettlementInfoByIdentity", async () => undefined);
  t.mock.method(recovery, "reconcileRecordedDepositReviews", async () => undefined);
  t.mock.method(state, "listReviews", async () => []);
  t.mock.method(state, "list", async () => deposits.map(deposit => ({ deposit, status: "pending" as const })));
  t.mock.method(state, "oldestPendingBlock", async () => undefined);
  t.mock.method(state, "pruneSettled", async () => undefined);
  t.mock.method(blocks, "getEffectiveLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "getEffectiveOnchainBlock", async () => 100);
  t.mock.method(blocks, "getLastProcessedBlock", async () => 100);
  t.mock.method(blocks, "recordScanProgress", async () => undefined);
  t.mock.method(blocks, "getLastOnchainCursorUpdatedAt", async () => Date.now());
  t.mock.method(quarantine, "listRawForRetry", async () => []);
  t.mock.method(quarantine, "oldestUnresolvedRawBlock", async () => undefined);
  t.mock.method(quarantine, "markDepositReviewHandoff", async () => undefined);
  t.mock.method(quarantine, "list", async () => []);
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getCurrentBlockNumber", async () => 100);
  t.mock.method(verification, "verifyDetectedDepositsBatch", async () => new Map(deposits.map(d => [verification.depositIdentity(d), { state: "verified" as const }])));
  const failed = t.mock.method(state, "markSettlementFailed", async () => undefined);
  const cleared = t.mock.method(state, "clearSettlementFailure", async () => undefined);
  const attempts: string[] = [];
  t.mock.method(bridge, "settleDeposit", async d => {
    attempts.push(d.depositId);
    const codes = ["MINT_CAPACITY", "FUNDING_REQUIRED", "DEPENDENCY_UNAVAILABLE", "UNKNOWN"] as const;
    throw Object.assign(new Error("settlement failed"), { issues: [processingIssue(codes[Number(d.depositId) - 1])] });
  });
  await reconcileExternalDeposits(CHAIN_ID);
  assert.deepEqual(attempts, ["1", "2", "3", "4"], "a blocked deposit must not starve the next one");
  assert.deepEqual(cleared.mock.calls.map(call => (call.arguments[0] as unknown as { depositId: string }).depositId), ["1", "2", "3"]);
  assert.deepEqual(failed.mock.calls.map(call => (call.arguments[0] as unknown as { depositId: string }).depositId), ["4"], "unknown failures retain the existing review grace");
});

// Exercise real persistence with a fresh journal for each test.
test.beforeEach(async (t: any) => {
  const { ProcessingIssueService, processingIssueService } = await import("../services/processingIssueService");
  const directory = issueTempDir(issuePath(issueTmpdir(), "processing-test-"));
  const isolated = new ProcessingIssueService(issuePath(directory, "issues.json"));
  for (const method of ["snapshot", "due", "record", "resolve"] as const) {
    t.mock.method(processingIssueService, method, isolated[method].bind(isolated) as any);
  }
  t.after(() => removeIssueDir(directory, { recursive: true, force: true }));
});

test("deposit audit walks a head window and one older window the main cursor has passed", () => {
  assert.deepEqual(planDepositAuditRanges(5000, 100, 800), {
    ranges: [[4201, 5000], [100, 899]],
    nextReconciliation: 900,
  });
  assert.deepEqual(planDepositAuditRanges(5000, 4900, 800), {
    ranges: [[4201, 5000]],
    nextReconciliation: 0,
  });
  assert.deepEqual(planDepositAuditRanges(5000, 9000, 800), {
    ranges: [[4201, 5000], [0, 799]],
    nextReconciliation: 800,
  });
});
