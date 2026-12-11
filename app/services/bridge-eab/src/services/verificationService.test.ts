import assert from "node:assert/strict";
import test from "node:test";
import { ethers } from "ethers";
import type { DepositArgs, DepositInfo } from "../types";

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
]) {
  process.env[name] ||= "test";
}

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";
const TRANSFER_EVENT_SIGNATURE = ethers.id("Transfer(address,address,uint256)");
const verificationService = import("./verificationService");
const mockFinality = async (
  t: any,
  blockHash = `0x${"cd".repeat(32)}`,
  finalizedBlock = 1_000_000,
) => {
  const rpc = await import("./rpcService");
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => finalizedBlock);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => blockHash.toLowerCase());
};

const chainId = 11155111;
process.env[`CHAIN_${chainId}_DEPOSIT_CONFIRMATIONS`] = "1";
const externalToken = "0x1111111111111111111111111111111111111111";
const depositRouter = "0x2222222222222222222222222222222222222222";
const custodyAddress = "0x3333333333333333333333333333333333333333";
const sender = "0x4444444444444444444444444444444444444444";
const amount = 100n;
const depositEvents = new ethers.Interface([
  "event DepositRouted(address indexed token,uint256 amount,address indexed sender,address indexed stratoAddress,address targetStratoToken,uint96 depositId)",
]);
const transfers = new ethers.Interface([
  "event Transfer(address indexed from,address indexed to,uint256 amount)",
]);

const deposit = (overrides: Partial<DepositInfo> = {}): DepositInfo => ({
  bridgeStatus: "1",
  externalSender: sender,
  externalToken,
  requestedAt: "1",
  stratoRecipient: sender,
  stratoToken: "0x5555555555555555555555555555555555555555",
  stratoTokenAmount: amount.toString(),
  timestamp: "1",
  externalChainId: chainId,
  externalTxHash: "0xabc",
  depositId: "1",
  externalDecimals: 18,
  depositRouter,
  custodyAddress,
  ...overrides,
});

const detectedDeposit = (
  depositId: string,
  externalLogIndex: number,
  overrides: Partial<DepositArgs> = {},
): DepositArgs => ({
  externalChainId: chainId,
  depositRouter,
  depositId,
  externalSender: sender,
  externalToken,
  externalTokenAmount: amount.toString(),
  observedExternalTokenAmount: amount.toString(),
  externalTxHash: `0x${"ab".repeat(32)}`,
  externalBlockHash: `0x${"cd".repeat(32)}`,
  externalBlockNumber: 16,
  externalBlockTimestamp: 1,
  externalLogIndex,
  detectedAt: 2,
  stratoRecipient: "0x6666666666666666666666666666666666666666",
  targetStratoToken: "0x7777777777777777777777777777777777777777",
  ...overrides,
});

const transferLog = (
  logIndex: number,
  overrides: {
    token?: string;
    from?: string;
    to?: string;
    amount?: bigint;
  } = {},
) => {
  const encoded = transfers.encodeEventLog(transfers.getEvent("Transfer")!, [
    overrides.from || sender,
    overrides.to || custodyAddress,
    overrides.amount ?? amount,
  ]);
  return {
    address: overrides.token || externalToken,
    topics: encoded.topics,
    data: encoded.data,
    logIndex: ethers.toBeHex(logIndex),
  };
};

const ethTracePair = (
  traceIndex: number,
  depositSender = sender,
  value = amount,
) => [
  {
    type: "call",
    traceAddress: [traceIndex],
    action: { callType: "call", from: depositSender, to: depositRouter, value: ethers.toBeHex(value) },
    result: {},
  },
  {
    type: "call",
    traceAddress: [traceIndex, 0],
    action: { callType: "call", from: depositRouter, to: custodyAddress, value: ethers.toBeHex(value) },
    result: {},
  },
];

const depositReceiptLog = (value: DepositArgs) => {
  const encoded = depositEvents.encodeEventLog(
    depositEvents.getEvent("DepositRouted")!,
    [
      value.externalToken,
      BigInt(value.observedExternalTokenAmount),
      value.externalSender,
      value.stratoRecipient,
      value.targetStratoToken,
      BigInt(value.depositId),
    ],
  );
  return {
    address: value.depositRouter,
    topics: encoded.topics,
    data: encoded.data,
    logIndex: ethers.toBeHex(value.externalLogIndex),
  };
};

test("uniquely matches two distinct ERC-20 deposits and transfers", async () => {
  const { verifyTransactionCustody } = await verificationService;
  const deposits = [
    detectedDeposit("1", 1),
    detectedDeposit("2", 3, {
      externalTokenAmount: "200",
      observedExternalTokenAmount: "200",
    }),
  ];
  const receipt = {
    logs: [transferLog(0), transferLog(2, { amount: 200n })],
  };
  assert.equal(
    verifyTransactionCustody(deposits, receipt, [], custodyAddress),
    null,
  );
});

test("uniquely matches two equal ERC-20 deposits to two equal transfers", async () => {
  const { verifyTransactionCustody } = await verificationService;
  assert.equal(
    verifyTransactionCustody(
      [detectedDeposit("1", 1), detectedDeposit("2", 3)],
      { logs: [transferLog(0), transferLog(2)] },
      [],
      custodyAddress,
    ),
    null,
  );
});

test("rejects two deposits that share one custody transfer", async () => {
  const { verifyTransactionCustody } = await verificationService;
  assert.match(
    verifyTransactionCustody(
      [detectedDeposit("1", 1), detectedDeposit("2", 2)],
      { logs: [transferLog(0)] },
      [],
      custodyAddress,
    )?.message || "",
    /custody transfer missing/,
  );
});

test("invalidates every deposit in a transaction when one transfer is reused", async (t) => {
  await mockFinality(t);
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const api = await import("../utils/api");
  const first = detectedDeposit("1", 1);
  const second = detectedDeposit("2", 2);
  let receiptRequests = 0;
  let traceRequests = 0;
  (api.fetch as any).post = async (_url: string, requests: any[]) =>
    requests.map((request) => {
      if (request.method === "eth_getTransactionReceipt") receiptRequests += 1;
      if (request.method === "trace_transaction") traceRequests += 1;
      return {
        id: request.id,
        result:
          request.method === "eth_getTransactionReceipt"
            ? {
                transactionHash: first.externalTxHash,
                blockHash: first.externalBlockHash,
                blockNumber: "0x10",
                status: "0x1",
                to: depositRouter,
                logs: [
                  transferLog(0),
                  depositReceiptLog(first),
                  depositReceiptLog(second),
                ],
              }
            : [],
      };
    });
  const { depositIdentity, verifyDetectedDepositsBatch } =
    await verificationService;
  const results = await verifyDetectedDepositsBatch(
    [first, second],
    17,
    custodyAddress,
  );
  assert.equal(results.get(depositIdentity(first))?.state, "invalid");
  assert.equal(results.get(depositIdentity(second))?.state, "invalid");
  assert.equal(receiptRequests, 1);
  assert.equal(traceRequests, 0);
});

test("rejects a duplicated deposit identity in the receipt", async (t) => {
  await mockFinality(t);
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const api = await import("../utils/api");
  const first = detectedDeposit("1", 1);
  const duplicate = detectedDeposit("1", 3);
  (api.fetch as any).post = async (_url: string, requests: any[]) =>
    requests.map((request) => ({
      id: request.id,
      result:
        request.method === "eth_getTransactionReceipt"
          ? {
              transactionHash: first.externalTxHash,
              blockHash: first.externalBlockHash,
              blockNumber: "0x10",
              status: "0x1",
              to: depositRouter,
              logs: [
                transferLog(0),
                depositReceiptLog(first),
                transferLog(2),
                depositReceiptLog(duplicate),
              ],
            }
          : [],
    }));
  const { depositIdentity, verifyDetectedDepositsBatch } =
    await verificationService;
  const results = await verifyDetectedDepositsBatch(
    [first],
    17,
    custodyAddress,
  );
  const result = results.get(depositIdentity(first));
  assert.equal(result?.state, "invalid");
  assert.match(
    result?.state === "invalid" ? result.error.message : "",
    /Duplicate deposit identity/,
  );
});

for (const [label, overrides] of [
  ["sender", { from: "0x8888888888888888888888888888888888888888" }],
  ["token", { token: "0x8888888888888888888888888888888888888888" }],
  ["custody", { to: "0x8888888888888888888888888888888888888888" }],
  ["amount", { amount: 99n }],
] as const) {
  test(`rejects an ERC-20 custody transfer with the wrong ${label}`, async () => {
    const { verifyTransactionCustody } = await verificationService;
    assert.match(
      verifyTransactionCustody(
        [detectedDeposit("1", 1)],
        { logs: [transferLog(0, overrides)] },
        [],
        custodyAddress,
      )?.message || "",
      /custody transfer missing/,
    );
  });
}

test("verifies mixed ERC-20 and ETH deposits in one transaction", async () => {
  const { verifyTransactionCustody } = await verificationService;
  assert.equal(
    verifyTransactionCustody(
      [
        detectedDeposit("1", 1),
        detectedDeposit("2", 2, { externalToken: ZERO_ADDRESS }),
      ],
      { logs: [transferLog(0)] },
      ethTracePair(0),
      custodyAddress,
    ),
    null,
  );
});

test("verifies two equal ETH deposits batched by a smart wallet", async () => {
  const { verifyTransactionCustody } = await verificationService;
  const smartWallet = "0x8888888888888888888888888888888888888888";
  assert.equal(
    verifyTransactionCustody(
      [
        detectedDeposit("1", 1, {
          externalSender: smartWallet,
          externalToken: ZERO_ADDRESS,
        }),
        detectedDeposit("2", 2, {
          externalSender: smartWallet,
          externalToken: ZERO_ADDRESS,
        }),
      ],
      { logs: [] },
      [...ethTracePair(0, smartWallet), ...ethTracePair(1, smartWallet)],
      custodyAddress,
    ),
    null,
  );
});

test("deduplicates exact repeated custody logs from an RPC", async () => {
  const { verifyTransactionCustody } = await verificationService;
  const repeated = transferLog(0);
  assert.equal(
    verifyTransactionCustody(
      [detectedDeposit("1", 1)],
      { logs: [repeated, { ...repeated }] },
      [],
      custodyAddress,
    ),
    null,
  );
});

test("rejects reordered custody logs that make ownership ambiguous", async () => {
  const { verifyTransactionCustody } = await verificationService;
  assert.match(
    verifyTransactionCustody(
      [detectedDeposit("1", 2), detectedDeposit("2", 3)],
      { logs: [transferLog(0), transferLog(1)] },
      [],
      custodyAddress,
    )?.message || "",
    /Ambiguous ERC20 custody transfers/,
  );
});

test("rejects conflicting duplicate ETH traces", async () => {
  const { verifyTransactionCustody } = await verificationService;
  const traces = ethTracePair(0);
  traces.push({
    ...traces[1],
    action: { ...traces[1].action, value: ethers.toBeHex(101n) },
  });
  assert.match(
    verifyTransactionCustody(
      [detectedDeposit("1", 0, { externalToken: ZERO_ADDRESS })],
      { logs: [] },
      traces,
      custodyAddress,
    )?.message || "",
    /Conflicting ETH traces/,
  );
});

test("rejects reordered ETH traces that do not match deposit order", async () => {
  const { verifyTransactionCustody } = await verificationService;
  const otherSender = "0x8888888888888888888888888888888888888888";
  assert.match(
    verifyTransactionCustody(
      [
        detectedDeposit("1", 1, { externalToken: ZERO_ADDRESS }),
        detectedDeposit("2", 2, {
          externalSender: otherSender,
          externalToken: ZERO_ADDRESS,
          externalTokenAmount: "200",
          observedExternalTokenAmount: "200",
        }),
      ],
      { logs: [] },
      [
        ...ethTracePair(0, otherSender, 200n),
        ...ethTracePair(1, sender, 100n),
      ],
      custodyAddress,
    )?.message || "",
    /does not uniquely match/,
  );
});

test("verifies an ERC-20 transfer to the configured vault custody address", async () => {
  const { validateDeposit, verifyErc20Deposit } = await verificationService;
  const context = validateDeposit(deposit(), chainId);
  assert(!(context instanceof Error));

  const receipt = {
    logs: [
      {
        address: externalToken,
        topics: [
          TRANSFER_EVENT_SIGNATURE,
          ethers.zeroPadValue(sender, 32),
          ethers.zeroPadValue(custodyAddress, 32),
        ],
        data: ethers.zeroPadValue(ethers.toBeHex(amount), 32),
      },
    ],
  };

  assert.equal(verifyErc20Deposit(receipt, context), null);
});

test("rejects an ERC-20 transfer to a different custody address", async () => {
  const { validateDeposit, verifyErc20Deposit } = await verificationService;
  const context = validateDeposit(deposit(), chainId);
  assert(!(context instanceof Error));

  const receipt = {
    logs: [
      {
        address: externalToken,
        topics: [
          TRANSFER_EVENT_SIGNATURE,
          ethers.zeroPadValue(sender, 32),
          ethers.zeroPadValue(sender, 32),
        ],
        data: ethers.zeroPadValue(ethers.toBeHex(amount), 32),
      },
    ],
  };

  assert.match(
    verifyErc20Deposit(receipt, context)?.message || "",
    /No ERC20 Transfer to custody/,
  );
});

test("verifies the DepositRouter internal ETH transfer to vault custody", async () => {
  const { validateDeposit, verifyEthDeposit } = await verificationService;
  const context = validateDeposit(
    deposit({ externalToken: ZERO_ADDRESS }),
    chainId,
  );
  assert(!(context instanceof Error));

  const receipt = { to: depositRouter };
  const traces = [
    {
      type: "call",
      action: {
        to: custodyAddress,
        value: ethers.toBeHex(amount),
      },
    },
  ];

  assert.equal(verifyEthDeposit(receipt, traces, context), null);
});

test("fails closed when custody is missing from chain configuration", async () => {
  const { validateDeposit } = await verificationService;
  const result = validateDeposit(deposit({ custodyAddress: "" }), chainId);
  assert(result instanceof Error);
  assert.match(result.message, /Custody address not configured/);
});

test("marks inconsistent RPC receipts as disagreement", async () => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://secondary-rpc";
  const api = await import("../utils/api");
  const txHash = `0x${"aa".repeat(32)}`;
  (api.fetch as any).post = async (url: string, requests: any[]) =>
    requests.map((request) => ({
      id: request.id,
      result: {
        transactionHash: txHash,
        blockHash:
          url === "https://primary-rpc"
            ? `0x${"11".repeat(32)}`
            : `0x${"22".repeat(32)}`,
        blockNumber: "0x10",
        status: "0x1",
        to: depositRouter,
        logs: [],
      },
    }));

  const { getTransactionReceiptsBatch } = await import("./rpcService");
  const receipts = await getTransactionReceiptsBatch(chainId, [txHash]);
  assert.equal(receipts.get(txHash)?.__rpcDisagreement, true);
  assert.equal(receipts.lagging?.size, 0);
  const full = (api.fetch as any).post;
  (api.fetch as any).post = async (url: string, requests: any[]) => url === "https://primary-rpc"
    ? full(url, requests) : requests.map((request) => ({ id: request.id, result: null }));
  const partial = await getTransactionReceiptsBatch(chainId, [txHash]);
  assert.equal(partial.size, 0);
  assert.equal(partial.lagging?.has(txHash), true, "a receipt only some RPCs have is reported as lagging, not absent");
  delete process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`];
});

test("restarts confirmation when a receipt is relocated by a reorg", async (t) => {
  await mockFinality(t, `0x${"11".repeat(32)}`);
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const api = await import("../utils/api");
  const txHash = `0x${"bb".repeat(32)}`;
  (api.fetch as any).post = async (_url: string, requests: any[]) =>
    requests.map((request) => ({
      id: request.id,
      result: request.method === "eth_getTransactionReceipt"
        ? {
            transactionHash: txHash,
            blockHash: `0x${"11".repeat(32)}`,
            blockNumber: "0x10",
            status: "0x1",
            to: depositRouter,
            logs: [],
          }
        : [],
    }));
  const detected: DepositArgs = {
    externalChainId: chainId,
    depositRouter,
    depositId: "1",
    externalSender: "0x1111111111111111111111111111111111111111",
    externalToken,
    externalTokenAmount: "100",
    observedExternalTokenAmount: "100",
    externalTxHash: txHash,
    externalBlockHash: `0x${"22".repeat(32)}`,
    externalBlockNumber: 16,
    externalBlockTimestamp: 1,
    externalLogIndex: 0,
    detectedAt: 2,
    stratoRecipient: "0x6666666666666666666666666666666666666666",
    targetStratoToken: "0x7777777777777777777777777777777777777777",
  };

  const { depositIdentity, verifyDetectedDepositsBatch } =
    await verificationService;
  const results = await verifyDetectedDepositsBatch(
    [detected],
    20,
    custodyAddress,
  );
  assert.equal(results.get(depositIdentity(detected))?.state, "relocated");
});

test("treats a lagging secondary RPC as retryable missing data", async () => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://lagging-rpc";
  const api = await import("../utils/api");
  const txHash = `0x${"cc".repeat(32)}`;
  (api.fetch as any).post = async (url: string, requests: any[]) =>
    requests.map((request) => ({
      id: request.id,
      result:
        url === "https://primary-rpc"
          ? {
              transactionHash: txHash,
              blockHash: `0x${"11".repeat(32)}`,
              blockNumber: "0x10",
              status: "0x1",
              to: depositRouter,
              logs: [],
            }
          : null,
    }));

  const { getTransactionReceiptsBatch } = await import("./rpcService");
  const receipts = await getTransactionReceiptsBatch(chainId, [txHash]);
  assert.equal(receipts.has(txHash), false);
  delete process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`];
});

test("normalizes hex casing when comparing RPC receipts", async () => {
  const { receiptFingerprint } = await import("./rpcService");
  const lower = {
    transactionHash: "0xabcd",
    blockHash: "0xcdef",
    blockNumber: "0xa",
    status: "0x1",
    to: "0xabcdef",
    logs: [{
      address: "0xabcdef",
      topics: ["0xabcd"],
      data: "0xcdef",
      logIndex: "0xa",
    }],
  };
  const upper = {
    transactionHash: "0xABCD",
    blockHash: "0xCDEF",
    blockNumber: "0xA",
    status: "0x1",
    to: "0xABCDEF",
    logs: [{
      address: "0xABCDEF",
      topics: ["0xABCD"],
      data: "0xCDEF",
      logIndex: "0xA",
    }],
  };
  assert.equal(receiptFingerprint(lower), receiptFingerprint(upper));
});

test("requests internal traces from every verification RPC", async () => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://secondary-rpc";
  const api = await import("../utils/api");
  const requestedUrls: string[] = [];
  (api.fetch as any).post = async (url: string, requests: any[]) => {
    requestedUrls.push(url);
    return requests.map((request) => ({ id: request.id, result: [] }));
  };

  const { getInternalTransactionsBatch } = await import("./rpcService");
  await getInternalTransactionsBatch(chainId, [`0x${"dd".repeat(32)}`]);
  assert.deepEqual(requestedUrls, ["https://primary-rpc", "https://secondary-rpc"]);
  delete process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`];
});

test("uses the lowest finalized head and requires a common canonical checkpoint", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://secondary-rpc";
  t.after(() => delete process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`]);
  const { fetch } = await import("../utils/api");
  const { getFinalizedBlockNumber } = await import("./rpcService");
  let disagree = false;
  t.mock.method(fetch, "post", async (url: string, request: any) => {
    const secondary = url.includes("secondary");
    if (request.method === "eth_blockNumber") {
      return { result: "0x20" };
    }
    if (request.params[0] === "finalized") {
      return { result: {
        number: secondary ? "0x20" : "0x1f",
        hash: `0x${(secondary ? "1" : "2").repeat(64)}`,
      } };
    }
    return { result: {
      number: request.params[0],
      hash: `0x${(request.params[0] === "0x20" ? "1" :
        disagree && secondary ? "4" : "2").repeat(64)}`,
    } };
  });
  assert.equal(await getFinalizedBlockNumber(chainId), 31);
  disagree = true;
  await assert.rejects(getFinalizedBlockNumber(chainId), /disagreement/);
});

test("waits for confirmations before tracing, then requires both RPCs on retry", async (t) => {
  const rpc = await import("./rpcService");
  let finalizedBlock = 15;
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => finalizedBlock);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => `0x${"cd".repeat(32)}`);
  const rpcEnv = [`CHAIN_${chainId}_RPC_URL`, `CHAIN_${chainId}_VERIFICATION_RPC_URLS`, `CHAIN_${chainId}_DEPOSIT_CONFIRMATIONS`];
  const original = rpcEnv.map((key) => process.env[key]);
  t.after(() => rpcEnv.forEach((key, index) => { if (original[index] === undefined) delete process.env[key]; else process.env[key] = original[index]; }));
  process.env[rpcEnv[0]] = "https://primary-rpc";
  process.env[rpcEnv[1]] = "https://secondary-rpc";
  process.env[rpcEnv[2]] = "12";
  const { fetch } = await import("../utils/api");
  const value = detectedDeposit("1", 0, { externalToken: ZERO_ADDRESS });
  const receipt = { transactionHash: value.externalTxHash, blockHash: value.externalBlockHash,
    blockNumber: "0x10", status: "0x1", to: depositRouter, logs: [depositReceiptLog(value)] };
  const traceUrls: string[] = [];
  let unavailable = true;
  t.mock.method(fetch, "post", async (url: string, requests: any[]) => requests.map((request) => {
    if (request.method === "eth_getTransactionReceipt") return { id: request.id, result: receipt };
    traceUrls.push(url);
    return unavailable && url.includes("secondary")
      ? { id: request.id, error: { code: -32000, message: "Trace not yet available" } }
      : { id: request.id, result: ethTracePair(0) };
  }));
  const { depositIdentity, verifyDetectedDepositsBatch } = await verificationService;
  const confirming = await verifyDetectedDepositsBatch([value], 27, custodyAddress);
  assert.equal(confirming.get(depositIdentity(value))?.state, "confirming");
  assert.deepEqual(traceUrls, []);
  const awaitingFinality = await verifyDetectedDepositsBatch([value], 28, custodyAddress);
  assert.equal(awaitingFinality.get(depositIdentity(value))?.state, "confirming");
  assert.deepEqual(traceUrls, []);
  finalizedBlock = 16;
  const unavailableResult = (await verifyDetectedDepositsBatch([value], 28, custodyAddress)).get(depositIdentity(value));
  assert.equal(unavailableResult?.state, "missing");
  assert.match(unavailableResult?.state === "missing" ? unavailableResult.error?.message || "" : "", /provider=secondary-rpc.*Trace not yet available/);
  unavailable = false;
  traceUrls.length = 0;
  const verified = await verifyDetectedDepositsBatch([value], 28, custodyAddress);
  assert.equal(verified.get(depositIdentity(value))?.state, "verified");
  assert.deepEqual(traceUrls, ["https://primary-rpc", "https://secondary-rpc"]);
});

test("reports trace RPC failures without exposing endpoint credentials and rejects malformed batches", async (t) => {
  const envKey = `CHAIN_${chainId}_RPC_URL`;
  const old = process.env[envKey];
  t.after(() => { if (old === undefined) delete process.env[envKey]; else process.env[envKey] = old; });
  const url = "https://rpc-user:rpc-password@primary-rpc/v2/secret-path?apiKey=secret-query";
  process.env[envKey] = url;
  const { fetch } = await import("../utils/api");
  const { getInternalTransactionsBatch } = await import("./rpcService");
  const hash = `0x${"dd".repeat(32)}`;
  const cases = [
    [{ id: 1, error: { code: -32601, message: `trace_transaction unavailable ${url} secret-path secret-query rpc-password` } }],
    [], [{ id: 1, result: [] }, { id: 1, result: [] }],
    [{ id: 1.5, result: [] }], [{ result: [] }], [null], [{ id: 1, result: null }],
    { error: { code: -32005, message: "Batch rate limit exceeded" } },
  ];
  for (const response of cases) {
    const mock = t.mock.method(fetch, "post", async () => response as any);
    const error = (await getInternalTransactionsBatch(chainId, [hash])).get(hash);
    assert.ok(error instanceof Error);
    assert.match(error.message, /provider=primary-rpc/);
    assert.doesNotMatch(error.message, /secret-path|secret-query|rpc-user|rpc-password/);
    if (response === cases[0]) {
      assert.ok(error.message.includes(hash));
      assert.match(error.message, /code=-32601.*trace_transaction unavailable/);
    }
    mock.mock.restore();
  }
});

test("accepts a router deposit invoked through a smart wallet", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const api = await import("../utils/api");
  const txHash = `0x${"ee".repeat(32)}`;
  const blockHash = `0x${"44".repeat(32)}`;
  await mockFinality(t, blockHash);
  const sender = "0x6666666666666666666666666666666666666666";
  const recipient = "0x7777777777777777777777777777777777777777";
  const targetToken = "0x8888888888888888888888888888888888888888";
  const depositEvents = new ethers.Interface([
    "event DepositRouted(address indexed token,uint256 amount,address indexed sender,address indexed stratoAddress,address targetStratoToken,uint96 depositId)",
  ]);
  const transfers = new ethers.Interface([
    "event Transfer(address indexed from,address indexed to,uint256 amount)",
  ]);
  const depositLog = depositEvents.encodeEventLog(
    depositEvents.getEvent("DepositRouted")!,
    [externalToken, 100n, sender, recipient, targetToken, 1],
  );
  const transferLog = transfers.encodeEventLog(
    transfers.getEvent("Transfer")!,
    [sender, custodyAddress, 100n],
  );
  (api.fetch as any).post = async (_url: string, requests: any[]) =>
    requests.map((request) => ({
      id: request.id,
      result: {
        transactionHash: txHash,
        blockHash,
        blockNumber: "0x10",
        status: "0x1",
        to: "0x9999999999999999999999999999999999999999",
        logs: [
          {
            address: externalToken,
            topics: transferLog.topics,
            data: transferLog.data,
            logIndex: "0x0",
          },
          {
            address: depositRouter,
            topics: depositLog.topics,
            data: depositLog.data,
            logIndex: "0x1",
          },
        ],
      },
    }));
  const detected: DepositArgs = {
    externalChainId: chainId,
    depositRouter,
    depositId: "1",
    externalSender: sender,
    externalToken,
    externalTokenAmount: "100",
    observedExternalTokenAmount: "100",
    externalTxHash: txHash,
    externalBlockHash: blockHash,
    externalBlockNumber: 16,
    externalBlockTimestamp: 1,
    externalLogIndex: 1,
    detectedAt: 2,
    stratoRecipient: recipient,
    targetStratoToken: targetToken,
  };

  const { depositIdentity, verifyDetectedDepositsBatch } =
    await verificationService;
  const results = await verifyDetectedDepositsBatch(
    [detected],
    17,
    custodyAddress,
  );
  assert.equal(results.get(depositIdentity(detected))?.state, "verified");
});

test("reuses providers and batches concurrent reads without caching mutable results", async () => {
  const { getChainProvider, closeChainProviders } = await import("./rpcService");
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const provider = getChainProvider(chainId);
  assert.equal(provider, getChainProvider(String(chainId)));
  const batches: any[][] = [];
  let height = 20;
  (provider as any)._send = async (payload: any) => {
    const requests = Array.isArray(payload) ? payload : [payload];
    batches.push(requests);
    return requests.map((request: any) => ({ id: request.id, jsonrpc: "2.0",
      result: request.method === "eth_chainId" ? ethers.toBeHex(chainId) : ethers.toBeHex(height),
    }));
  };
  try {
    await Promise.all([provider.getBlockNumber(), provider.getBalance(sender)]);
    assert(batches.some((batch) => batch.some((request) => request.method === "eth_blockNumber") &&
      batch.some((request) => request.method === "eth_getBalance")));
    height = 21;
    assert.equal(await provider.getBlockNumber(), 21);
    process.env[`CHAIN_${chainId}_RPC_URL`] = "https://replacement-rpc";
    assert.notEqual(provider, getChainProvider(chainId));
  } finally {
    closeChainProviders();
    process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  }
});

test("fetches ETH traces from the full receipt even when only the ERC-20 deposit was observed", async (t) => {
  await mockFinality(t);
  const api = await import("../utils/api");
  const token = detectedDeposit("1", 1);
  const native = detectedDeposit("2", 2, { externalToken: ZERO_ADDRESS });
  let traces = 0;
  (api.fetch as any).post = async (_url: string, requests: any[]) => requests.map((request) => {
    if (request.method === "trace_transaction") traces++;
    return { id: request.id, result: request.method === "eth_getTransactionReceipt" ? {
      transactionHash: token.externalTxHash, blockHash: token.externalBlockHash,
      blockNumber: "0x10", status: "0x1", to: depositRouter,
      logs: [transferLog(0), depositReceiptLog(token), depositReceiptLog(native)],
    } : ethTracePair(0) };
  });
  const { depositIdentity, verifyDetectedDepositsBatch } = await verificationService;
  const results = await verifyDetectedDepositsBatch([token], 100, custodyAddress);
  assert.equal(traces, 1);
  assert.equal(results.get(depositIdentity(token))?.state, "verified");
});

test("rejects mismatching traces and missing independent RPCs", async () => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://secondary-rpc";
  const api = await import("../utils/api");
  const { getInternalTransactionsBatch, validateVerificationRpcEndpoints } = await import("./rpcService");
  (api.fetch as any).post = async (url: string, requests: any) => Array.isArray(requests)
    ? requests.map((request) => ({ id: request.id, result: [{ type: "call", traceAddress: [], action: { value: url.includes("primary") ? "0x1" : "0x2" } }] }))
    : { result: "0x1" };
  const disagreement = (await getInternalTransactionsBatch(chainId, [`0x${"dd".repeat(32)}`])).get(`0x${"dd".repeat(32)}`);
  assert.ok(disagreement instanceof Error);
  assert.match(disagreement.message, /Trace RPC disagreement/);
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://primary-rpc/different-key";
  await assert.rejects(validateVerificationRpcEndpoints(chainId), /two distinct/);
  process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`] = "https://secondary-rpc";
  (api.fetch as any).post = async () => ({ result: "0xffff" });
  await assert.rejects(validateVerificationRpcEndpoints(chainId), /chain ID mismatch/);
  delete process.env[`CHAIN_${chainId}_VERIFICATION_RPC_URLS`];
});

test("isolates and parallelizes canonical block read failures", async (t) => {
  const rpc = await import("./rpcService");
  const bad = detectedDeposit("1", 1);
  const good = detectedDeposit("2", 1, {
    externalTxHash: `0x${"de".repeat(32)}`,
    externalBlockHash: `0x${"ce".repeat(32)}`,
    externalBlockNumber: 17,
  });
  const receipt = (value: DepositArgs) => ({
    transactionHash: value.externalTxHash,
    blockHash: value.externalBlockHash,
    blockNumber: ethers.toBeHex(value.externalBlockNumber),
    status: "0x1",
    to: depositRouter,
    logs: [transferLog(0), depositReceiptLog(value)],
  });
  const receiptReads = t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([
    [bad.externalTxHash, receipt(bad)],
    [good.externalTxHash, receipt(good)],
  ]));
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  let active = 0, maxActive = 0, badBlockUnavailable = true;
  t.mock.method(rpc, "getVerifiedBlockHash", async (_chainId, blockNumber) => {
    active++;
    maxActive = Math.max(maxActive, active);
    await new Promise<void>((resolve) => setImmediate(resolve));
    active--;
    if (blockNumber === bad.externalBlockNumber) {
      if (badBlockUnavailable) throw new Error("RPC unavailable");
      return `0x${"ff".repeat(32)}`;
    }
    return good.externalBlockHash;
  });

  const { depositIdentity, verifyDetectedDepositsBatch } = await verificationService;
  const results = await verifyDetectedDepositsBatch([bad, good], 100, custodyAddress);
  const failed = results.get(depositIdentity(bad));
  assert.equal(failed?.state, "missing");
  assert.match(failed?.state === "missing" ? failed.error?.message || "" : "", /RPC unavailable/);
  assert.equal(results.get(depositIdentity(good))?.state, "verified");
  assert.equal(maxActive, 2);

  badBlockUnavailable = false;
  const inconsistent = await verifyDetectedDepositsBatch([bad, good], 100, custodyAddress);
  const mismatch = inconsistent.get(depositIdentity(bad));
  assert.equal(mismatch?.state, "missing");
  assert.match(mismatch?.state === "missing" ? mismatch.error?.message || "" : "", /RPC evidence disagree/);
  assert.equal(inconsistent.get(depositIdentity(good))?.state, "verified");

  receiptReads.mock.mockImplementation(async () => Object.assign(
    new Map([[good.externalTxHash, receipt(good)]]), { lagging: new Set([bad.externalTxHash]) }));
  const upperCased = { ...good, externalTxHash: `0x${good.externalTxHash.slice(2).toUpperCase()}` };
  const lagged = await verifyDetectedDepositsBatch([bad, upperCased], 100, custodyAddress);
  const lagging = lagged.get(depositIdentity(bad));
  assert.match(lagging?.state === "missing" ? lagging.error?.message || "" : "", /not yet available from every RPC/);
  assert.equal(lagged.get(depositIdentity(upperCased))?.state, "verified", "hash casing does not hide a receipt");
});

for (const failure of ["missing", "error", "disagreement", "duplicate", "malformed", "empty"]) {
  test(`isolates ${failure} traces while verifying other ETH and ERC-20 transactions`, async (t) => {
    await mockFinality(t);
    const rpcKey = `CHAIN_${chainId}_VERIFICATION_RPC_URLS`;
    const old = process.env[rpcKey];
    process.env[rpcKey] = "https://secondary-rpc";
    t.after(() => { if (old === undefined) delete process.env[rpcKey]; else process.env[rpcKey] = old; });
    process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
    const bad = detectedDeposit("1", 0, { externalToken: ZERO_ADDRESS });
    const good = detectedDeposit("2", 0, { externalToken: ZERO_ADDRESS, externalTxHash: `0x${"de".repeat(32)}` });
    const erc20 = detectedDeposit("3", 1, { externalTxHash: `0x${"ef".repeat(32)}` });
    const deposits = [bad, good, erc20];
    const { fetch } = await import("../utils/api");
    t.mock.method(fetch, "post", async (url: string, requests: any[]) => requests.flatMap<any>((request) => {
      const value = deposits.find((item) => item.externalTxHash === request.params[0])!;
      if (request.method === "eth_getTransactionReceipt") return [{ id: request.id, result: {
        transactionHash: value.externalTxHash, blockHash: value.externalBlockHash,
        blockNumber: "0x10", status: "0x1", to: depositRouter,
        logs: [...(value === erc20 ? [transferLog(0)] : []), depositReceiptLog(value)],
      } }];
      if (url.includes("secondary") && value === bad) {
        if (failure === "missing") return [];
        if (failure === "error") return [{ id: request.id, error: { code: -32000, message: "Trace not yet available" } }];
        if (failure === "empty") return [{ id: request.id, result: [] }];
        if (failure === "malformed") return [{ id: request.id, result: [null] }];
        if (failure === "duplicate") return [{ id: request.id, result: ethTracePair(0) }, { id: request.id, result: ethTracePair(0) }];
        return [{ id: request.id, result: ethTracePair(1) }];
      }
      return [{ id: request.id, result: ethTracePair(0) }];
    }));
    const { depositIdentity, verifyDetectedDepositsBatch } = await verificationService;
    const results = await verifyDetectedDepositsBatch(deposits, 100, custodyAddress);
    const failed = results.get(depositIdentity(bad));
    assert.equal(failed?.state, "missing");
    assert.ok(failed?.state === "missing" && failed.error instanceof Error);
    assert.equal(results.get(depositIdentity(good))?.state, "verified");
    assert.equal(results.get(depositIdentity(erc20))?.state, "verified");
  });
}

test("bounds trace batches and continues after a batch transport failure", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const { fetch } = await import("../utils/api");
  const { getInternalTransactionsBatch } = await import("./rpcService");
  const { RPC_BATCH_LIMIT } = await import("../config");
  const hashes = Array.from({ length: RPC_BATCH_LIMIT + 1 }, (_, i) => ethers.toBeHex(i + 1, 32));
  const sizes: number[] = [];
  t.mock.method(fetch, "post", async (_url: string, requests: any[]) => {
    sizes.push(requests.length);
    if (requests[0].params[0] === hashes[0]) throw new Error("connection timed out");
    return requests.map((request) => ({ id: request.id, result: ethTracePair(0) }));
  });
  const results = await getInternalTransactionsBatch(chainId, hashes);
  assert.deepEqual(sizes, [RPC_BATCH_LIMIT, 1]);
  for (const hash of hashes.slice(0, -1)) assert.ok(results.get(hash) instanceof Error);
  assert.deepEqual(results.get(hashes.at(-1)!), ethTracePair(0));
});

test("normalizes callTracer fallback before comparing trace providers", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const rpcKey = `CHAIN_${chainId}_VERIFICATION_RPC_URLS`;
  const old = process.env[rpcKey];
  process.env[rpcKey] = "https://secondary-rpc";
  t.after(() => { if (old === undefined) delete process.env[rpcKey]; else process.env[rpcKey] = old; });
  const hash = ethers.toBeHex(42, 32);
  const call = {
    type: "CALL",
    from: sender,
    to: depositRouter,
    value: "0x1",
    input: "0x",
    output: "0x",
  };
  const { fetch } = await import("../utils/api");
  t.mock.method(fetch, "post", async (url: string, requests: any[]) =>
    requests.map((request) => {
      if (request.method === "debug_traceTransaction") {
        return { id: request.id, result: call };
      }
      if (url.includes("secondary")) {
        return { id: request.id, error: { code: -32601, message: "method not found" } };
      }
      return { id: request.id, result: [{
        type: "call",
        traceAddress: [],
        action: {
          callType: "call",
          from: call.from,
          to: call.to,
          value: call.value,
          input: call.input,
        },
        result: { output: call.output },
      }] };
    }));
  const { getInternalTransactionsBatch } = await import("./rpcService");
  const result = (await getInternalTransactionsBatch(chainId, [hash])).get(hash);
  assert.ok(Array.isArray(result));
  assert.equal(result[0].traceAddress.length, 0);
});

test("startup checks real mined transaction traces on every RPC and skips empty blocks", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const rpcKey = `CHAIN_${chainId}_VERIFICATION_RPC_URLS`;
  const old = process.env[rpcKey];
  process.env[rpcKey] = "https://secondary-rpc";
  t.after(() => { if (old === undefined) delete process.env[rpcKey]; else process.env[rpcKey] = old; });
  const { fetch } = await import("../utils/api");
  const { validateVerificationRpcEndpoints } = await import("./rpcService");
  const traced: string[] = [];
  const nullHash = ethers.toBeHex(40, 32);
  const emptyHash = ethers.toBeHex(41, 32);
  const hash = ethers.toBeHex(42, 32);
  t.mock.method(fetch, "post", async (url: string, request: any) => {
    if (request.method === "eth_chainId") return { result: ethers.toBeHex(chainId) };
    if (request.method === "eth_getBlockByNumber") return { result: {
      number: "0x64", hash: ethers.toBeHex(100, 32),
      transactions: [], parentHash: ethers.toBeHex(1, 32),
    } };
    if (request.method === "eth_getBlockByHash") return { result: { transactions: [nullHash, emptyHash, hash] } };
    assert.equal(request.method, "trace_transaction");
    if (request.params[0] === nullHash) return { result: null };
    if (request.params[0] === emptyHash) return { result: [] };
    assert.deepEqual(request.params, [hash]);
    traced.push(url);
    return { result: ethTracePair(0) };
  });
  await validateVerificationRpcEndpoints(chainId);
  assert.deepEqual(traced.sort(), ["https://primary-rpc", "https://secondary-rpc"]);
});

test("startup accepts callTracer fallback and can skip trace probing", async (t) => {
  process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
  const rpcKey = `CHAIN_${chainId}_VERIFICATION_RPC_URLS`;
  const old = process.env[rpcKey];
  process.env[rpcKey] = "https://secondary-rpc";
  t.after(() => { if (old === undefined) delete process.env[rpcKey]; else process.env[rpcKey] = old; });
  const { fetch } = await import("../utils/api");
  let blocks = 0;
  t.mock.method(fetch, "post", async (_url: string, request: any) => {
    if (request.method === "eth_chainId") return { result: ethers.toBeHex(chainId) };
    if (request.method === "eth_getBlockByNumber") {
      blocks++;
      return { result: {
        number: "0x64", hash: ethers.toBeHex(100, 32),
        transactions: [ethers.toBeHex(1, 32)],
      } };
    }
    if (request.method === "trace_transaction") {
      return { error: { code: -32601, message: "method not found" } };
    }
    assert.equal(request.method, "debug_traceTransaction");
    return { result: {
      type: "CALL",
      from: sender,
      to: depositRouter,
      value: "0x1",
      input: "0x",
      output: "0x",
    } };
  });
  const { validateVerificationRpcEndpoints } = await import("./rpcService");
  await validateVerificationRpcEndpoints(chainId);
  assert.equal(blocks, 4);
  blocks = 0;
  await validateVerificationRpcEndpoints(chainId, false);
  assert.equal(blocks, 2);
});

for (const failure of ["unsupported", "empty", "malformed", "transport", "no-transactions"]) {
  test(`startup rejects ${failure} trace support and redacts credentials`, async (t) => {
    const rpcKey = `CHAIN_${chainId}_VERIFICATION_RPC_URLS`;
    const old = process.env[rpcKey];
    const url = "https://rpc-user:rpc-password@secondary-rpc/v2/secret-path?key=secret-query";
    process.env[`CHAIN_${chainId}_RPC_URL`] = "https://primary-rpc";
    process.env[rpcKey] = url;
    t.after(() => { if (old === undefined) delete process.env[rpcKey]; else process.env[rpcKey] = old; });
    const { fetch } = await import("../utils/api");
    const { validateVerificationRpcEndpoints } = await import("./rpcService");
    const { TRACE_RPC_PROBE_BLOCKS } = await import("../config");
    let blocks = 0;
    t.mock.method(fetch, "post", async (endpoint: string, request: any) => {
      if (request.method === "eth_chainId") return { result: ethers.toBeHex(chainId) };
      if (request.method.startsWith("eth_getBlock")) {
        if (endpoint === url) blocks++;
        return { result: {
          number: "0x64", hash: ethers.toBeHex(100, 32),
          transactions: endpoint === url && failure === "no-transactions" ? [] : [ethers.toBeHex(1, 32)],
          parentHash: ethers.toBeHex(2, 32),
        } };
      }
      assert.equal(request.method, "trace_transaction");
      if (endpoint !== url) return { result: ethTracePair(0) };
      if (failure === "transport") throw new Error(`Failed ${url}`);
      if (failure === "unsupported") return { error: { code: -32601, message: `trace_transaction unsupported ${url}` } };
      return { result: failure === "empty" ? [] : [null] };
    });
    await assert.rejects(validateVerificationRpcEndpoints(chainId), (error: Error) => {
      assert.match(error.message, /provider=secondary-rpc/);
      assert.doesNotMatch(error.message, /rpc-user|rpc-password|secret-path|secret-query/);
      return true;
    });
    if (failure === "no-transactions") assert.equal(blocks, TRACE_RPC_PROBE_BLOCKS + 1);
  });
}
