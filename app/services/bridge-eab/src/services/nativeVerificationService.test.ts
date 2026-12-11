import { mkdtempSync as issueTempDir, rmSync as removeIssueDir } from "node:fs";
import { tmpdir as issueTmpdir } from "node:os";
import { join as issuePath } from "node:path";
import assert from "node:assert/strict";
import test from "node:test";
import { AbiCoder, Interface, keccak256 } from "ethers";
for (const name of [
  "ALCHEMY_API_KEY",
  "BA_USERNAME",
  "BA_PASSWORD",
  "CLIENT_SECRET",
  "CLIENT_ID",
  "OPENID_DISCOVERY_URL",
  "EXTERNAL_ASSET_BRIDGE_ADDRESS",
  "STRATO_NATIVE_BRIDGE_ADDRESS",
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
  "SENDGRID_API_KEY",
  "STRATO_NODE_URL",
  "VAULT_PROXY_ADDRESS",
  "VOUCHER_CONTRACT_ADDRESS",
]) {
  process.env[name] ||= "1111111111111111111111111111111111111111";
}
process.env.SENDGRID_API_KEY = "SG.test.test";


const address = (digit: string) => `0x${digit.repeat(40)}`;
const iface = new Interface([
  "event RedemptionRequested(address indexed representationToken,uint256 amount,address indexed sender,address indexed stratoRecipient,uint96 redemptionId)",
  "event RedemptionRequestedWithRoute(address indexed representationToken,uint256 amount,address indexed sender,address indexed stratoRecipient,uint96 redemptionId,address actionToken,uint256 minFinalOut)",
]);
const log = (routed: boolean, id = 1) => ({
  ...iface.encodeEventLog(iface.getEvent(routed ? "RedemptionRequestedWithRoute" : "RedemptionRequested")!,
    [address("1"), 100, address("2"), address("3"), id, ...(routed ? [address("4"), 95] : [])]),
  address: address("5"), transactionHash: `0x${"6".repeat(64)}`,
  logIndex: `0x${id.toString(16)}`,
});

test("native mint recovery shrinks capped log ranges without skipping matching mints", async t => {
  const rpcUrl = process.env.CHAIN_11155111_RPC_URL;
  process.env.CHAIN_11155111_RPC_URL = "https://rpc.test";
  t.after(() => { if (rpcUrl === undefined) delete process.env.CHAIN_11155111_RPC_URL; else process.env.CHAIN_11155111_RPC_URL = rpcUrl; });
  const { JsonRpcProvider } = await import("ethers");
  const { NATIVE_MINT_EVENT_ABI } = await import("../config/bridgeAbi");
  const { getExistingNativeMintTxHash } = await import("./nativeMintService");
  const mintInterface = new Interface(NATIVE_MINT_EVENT_ABI);
  const w: any = { externalChainId: "11155111", externalBridge: address("5"), withdrawalId: "17",
    stratoToken: address("1"), representationToken: address("2"), externalRecipient: address("3"),
    externalTokenAmount: "100", requestedAt: "15600" };
  const event = mintInterface.encodeEventLog(mintInterface.getEvent("RepresentationMinted")!,
    [2001, address("4"), 17, w.stratoToken, w.representationToken, w.externalRecipient, 100, `0x${"a".repeat(64)}`]);
  t.mock.method(JsonRpcProvider.prototype, "getBlock", async (tag: any) => {
    const number = tag === "latest" ? 3000 : Number(tag);
    return { number, timestamp: number * 12 } as any;
  });
  let present = true, unavailable = false;
  const covered = new Set<number>();
  const ranges: number[][] = [];
  t.mock.method(JsonRpcProvider.prototype, "getLogs", async (filter: any) => {
    const from = Number(filter.fromBlock), to = Number(filter.toBlock);
    ranges.push([from, to]);
    assert.equal(filter.address.toLowerCase(), w.externalBridge);
    assert.deepEqual(filter.topics, mintInterface.encodeFilterTopics("RepresentationMinted", [null, address("4"), 17, w.stratoToken]));
    if (unavailable || to - from + 1 > 100) throw new Error("RPC range limit");
    for (let n = from; n <= to; n++) covered.add(n);
    return present && from <= 1500 && to >= 1500 ? [{ ...event, transactionHash: "mint-hash" }] as any : [];
  });
  assert.equal(await getExistingNativeMintTxHash(w, 2001n, address("4")), "mint-hash");
  assert.equal(ranges[0][1] - ranges[0][0] + 1, 1000);
  present = false; covered.clear();
  assert.equal(await getExistingNativeMintTxHash(w, 2001n, address("4")), null);
  assert.equal(covered.size, 2001);
  assert.equal(Math.min(...covered), 1000, "search begins one hour before requestedAt");
  assert.equal(Math.max(...covered), 3000);
  unavailable = true;
  await assert.rejects(getExistingNativeMintTxHash(w, 2001n, address("4")), /RPC range limit/);
  assert.equal(ranges.at(-1)![0], ranges.at(-1)![1], "single-block failures propagate instead of reporting no mint");
});

test("native polling decoder distinguishes plain and routed events and rejects incomplete intent", async () => {
  const { matchesNativeDeposit, parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const routed = parseNativeDepositLog(1, log(true))!;
  const plain = parseNativeDepositLog(1, log(false))!;
  assert.equal(routed.actionToken, address("4"));
  assert.equal(routed.minFinalOut, "95");
  assert.equal(routed.stratoTokenAmount, "100");
  assert.equal(routed.stratoRecipient, address("3"));
  assert.equal(plain.minFinalOut, "0");
  assert.equal(matchesNativeDeposit(plain, { ...plain, actionToken: "" }), true);
  assert.equal(matchesNativeDeposit(plain, { ...plain, actionToken: undefined }), true);
  assert.equal(matchesNativeDeposit(plain, { ...plain, actionToken: "", minFinalOut: "1" }), false);
  assert.equal(matchesNativeDeposit(routed, { ...routed, actionToken: "" }), false);
  assert.throws(() => parseNativeDepositLog(1, { ...log(true), data: log(false).data }), /Invalid native/);
  assert.equal(parseNativeDepositLog(1, { ...log(true), topics: ["0xother"] }), null);
});

test("native mint completion requires independent finality and every committed withdrawal field", async t => {
  const rpc = await import("./rpcService");
  const { verifyNativeMint } = await import("./nativeVerificationService");
  const { NATIVE_MINT_EVENT_ABI } = await import("../config/bridgeAbi");
  const mint = new Interface(NATIVE_MINT_EVENT_ABI);
  const sourceChain = 9007199254740993123n;
  const sourceBridge = address("1");
  const txHash = `0x${"a".repeat(64)}`;
  const withdrawal = {
    withdrawalId: "7", externalChainId: "1", externalBridge: address("2"),
    stratoToken: address("3"), representationToken: address("4"), externalRecipient: address("5"),
    externalTokenAmount: "100", bridgeStatus: "2", externalTxHash: "", requestedAt: "1",
    stratoSender: address("6"), stratoTokenAmount: "100", timestamp: "1",
  };
  const mintId = keccak256(AbiCoder.defaultAbiCoder().encode(
    ["uint256", "address", "uint256"], [sourceChain, sourceBridge, 7],
  ));
  const fields = [sourceChain, sourceBridge, 7, address("3"), address("4"), address("5"), 100, mintId];
  const event = (values = fields) => ({ address: address("2"),
    ...mint.encodeEventLog(mint.getEvent("RepresentationMinted")!, values) });
  const valid = { status: "0x1", blockNumber: "0x64", blockHash: `0x${"b".repeat(64)}`, transactionHash: txHash, logs: [event()] };
  let receipt: any = valid, head = 111, finalized = 112;
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  // Each height is recorded when its read completes, so a canonical read started alongside them is caught too.
  const reads: string[] = [];
  const settle = () => new Promise((resolve) => setImmediate(resolve));
  t.mock.method(rpc, "getVerificationBlockNumber", async () => { await settle(); reads.push("latest"); return head; });
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => { await settle(); reads.push("finalized"); return finalized; });
  t.mock.method(rpc, "getVerifiedBlockHash", async () => { reads.push("canonical"); return valid.blockHash; });
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[txHash, receipt]]));
  const verify = () => verifyNativeMint(withdrawal, sourceChain, sourceBridge, txHash);
  const pending = (error: any) => error.issues?.[0]?.code === "CONFIRMATIONS_PENDING";
  await assert.rejects(verify(), pending);
  head = 112;
  finalized = 99;
  await assert.rejects(verify(), pending);
  finalized = 112;
  reads.length = 0;
  await verify();
  assert.deepEqual(reads, ["latest", "finalized", "canonical"], "the canonical hash is read only after both heights are known");
  receipt = { ...valid, __rpcDisagreement: true };
  await assert.rejects(verify(), (error: any) =>
    error.issues?.[0]?.code === "DEPENDENCY_UNAVAILABLE");
  for (const incomplete of [undefined,
    { ...valid, blockNumber: "invalid" }, { ...valid, blockNumber: "0xffff" }]) {
    receipt = incomplete;
    await assert.rejects(verify(), pending);
  }
  for (let index = 0; index < fields.length; index++) {
    const values = [...fields];
    values[index] = [0, 2, 6].includes(index) ? 999 : index === 7 ? `0x${"f".repeat(64)}` : address("9");
    receipt = { ...valid, logs: [event(values)] };
    await assert.rejects(verify(), /does not match/);
  }
  for (const bad of [{ ...valid, status: "0x0" }, { ...valid, logs: [] },
    { ...valid, transactionHash: `0x${"c".repeat(64)}` },
    { ...valid, logs: [{ ...event(), address: address("9") }] },
    { ...valid, logs: [{ ...event(), removed: true }] }]) {
    receipt = bad;
    await assert.rejects(verify(), /does not match/);
  }
  receipt = { ...valid, blockHash: undefined };
  await assert.rejects(verify(), pending);
  receipt = valid;
  await verify();
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => { throw new Error("RPC unavailable"); });
  await assert.rejects(verify(), /RPC unavailable/);
});

test("native instant retries reuse submitted mints and Safe execution cannot bypass verification", async t => {
  const { config } = await import("../config");
  const api = await import("../utils/api");
  const strato = await import("../utils/stratoHelper");
  const mint = await import("./nativeMintService");
  const verification = await import("./nativeVerificationService");
  const attestations = await import("./settlementAttestationService");
  const bridge = await import("./bridgeService");
  const { JsonRpcProvider } = await import("ethers");
  const source = config.nativeBridge.address;
  config.nativeBridge.address = address("1");
  t.after(() => { config.nativeBridge.address = source; });
  process.env.CHAIN_1_RPC_URL = "https://rpc.test";
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("9");
  t.mock.method(api.eth, "get", async () => ({ networkID: "9007199254740993123" }));
  t.mock.method(JsonRpcProvider.prototype, "getBlock", async () => ({ timestamp: 1000 } as any));
  const record = {
    withdrawalId: "501", externalChainId: "1", externalBridge: address("2"),
    stratoToken: address("3"), representationToken: address("4"), externalRecipient: address("5"),
    externalTokenAmount: "100", bridgeStatus: "2", externalTxHash: "", requestedAt: "1",
    stratoSender: address("6"), stratoTokenAmount: "100", timestamp: "1", nativeMintNotBefore: "1", useInstantPath: true,
  };
  const cirrus = await import("./cirrusService");
  t.mock.method(cirrus, "getNativeWithdrawalById", async () => record);
  t.mock.method(mint, "buildNativeMintRequest", async (withdrawal, _chain, _source, destination) => {
    assert.equal(destination, record.externalBridge, "use the committed bridge, not mutable environment routing");
    return { idempotencyKey: withdrawal.withdrawalId } as any;
  });
  t.mock.method(mint, "getExistingNativeMintTxHash", async () => null);
  let validitySeconds = 10n ** 9n;
  t.mock.method(mint, "getAttestationConfiguration", async () => ({ validitySeconds, signerSetVersion: 1n }));
  const submitted = t.mock.method(mint, "executeNativeMint", async () => "mint-hash");
  const proposed = t.mock.method(mint, "proposeNativeMint", async () => "proposal-hash");
  const operatorCalls: any[] = [];
  t.mock.method(strato, "execute", async call => { operatorCalls.push(call); return {} as any; });
  let confirmed = false, reorged = false;
  const verified: string[] = [];
  t.mock.method(verification, "verifyNativeMint", async (_withdrawal, chain, source, hash) => {
    assert.equal(chain, 9007199254740993123n);
    assert.equal(source, address("1"));
    verified.push(hash);
    if (reorged) throw new Error("Native receipt block is not canonical");
    if (!confirmed) throw Object.assign(new Error("Native mint awaiting confirmations"),
      { issues: [{ code: "CONFIRMATIONS_PENDING", details: { observedConfirmations: "3" } }] });
  });
  t.mock.method(attestations, "attestNativeWithdrawal", async () => undefined);
  const calls: any[] = [];
  t.mock.method(strato, "executeAsRelayer", async (call: any) => { calls.push(call); return {} as any; });
  const processing = await import("./processingIssueService");
  const due = t.mock.method(processing.processingIssueService, "due", async () => true);
  await bridge.finalizeNativeWithdrawalBatch([record], true);
  await bridge.queueManualNativeWithdrawalBatch(
    [{ ...record, withdrawalId: "500", useInstantPath: false }],
    true,
  );
  assert.equal(submitted.mock.callCount(), 0, "paused withdrawals must not mint externally");
  assert.equal(proposed.mock.callCount(), 0, "paused withdrawals must not create Safe proposals");
  assert.equal(operatorCalls.length, 0, "paused withdrawals must not advance on STRATO");
  assert.equal(calls.length, 0, "paused withdrawals must not finalize on STRATO");
  due.mock.mockImplementationOnce(async () => false);
  assert.equal(await bridge.finalizeNativeWithdrawalBatch([record], false), false);
  assert.equal(submitted.mock.callCount(), 0, "a new mint attempt waits for its recorded retry time");
  await assert.rejects(bridge.finalizeNativeWithdrawalBatch([record], false), /awaiting confirmations/);
  assert.equal(calls.length, 0);
  await assert.rejects(bridge.finalizeNativeWithdrawalBatch([record], false), /awaiting confirmations/);
  assert.equal(submitted.mock.callCount(), 1, "confirmation polling must not submit another mint");
  reorged = true;
  await assert.rejects(bridge.finalizeNativeWithdrawalBatch([record], false), /not canonical/);
  reorged = false;
  validitySeconds = 10n;
  await assert.rejects(bridge.finalizeNativeWithdrawalBatch([record], false), /governance cancellation is required/,
    "a reorged mint is forgotten, so the expiry check runs again");
  validitySeconds = 10n ** 9n;
  submitted.mock.mockImplementationOnce(async () => "second-mint-hash");
  confirmed = true;
  await bridge.finalizeNativeWithdrawalBatch([record], false);
  assert.equal(submitted.mock.callCount(), 2, "a reorged mint is submitted again while the attestation is valid");
  assert.deepEqual(verified, ["mint-hash", "mint-hash", "mint-hash", "second-mint-hash"]);
  assert.equal(calls[0].method, "finalizeWithdrawal");
  assert.equal(calls[0].args.externalTxHash, "second-mint-hash");
  calls.length = 0;
  let proposalExecution: any = { status: "executed", txHash: "safe-hash" };
  t.mock.method(mint, "getNativeMintProposalExecution", async () => proposalExecution);
  const manual = { ...record, withdrawalId: "502", useInstantPath: false, nativeMintProposalHash: "a".repeat(64) };
  confirmed = false;
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(calls.length, 0, "Safe API success alone must not finalize custody accounting");
  confirmed = true;
  due.mock.mockImplementationOnce(async () => false);
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(calls.length, 0, "a failed proposal sync waits for its recorded retry time");
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(calls[0].method, "finalizeWithdrawal");
  assert.equal(calls[0].args.externalTxHash, "safe-hash");
  let current: any = { bridgeStatus: "3", externalTxHash: "0xMINT-HASH" };
  t.mock.method(cirrus, "getNativeWithdrawalById", async () => current);
  t.mock.method(strato, "executeAsRelayer", async () => { throw new Error("SNB: bad state"); });
  t.mock.method(mint, "getExistingNativeMintTxHash", async () => "mint-hash");
  assert.equal(await bridge.finalizeNativeWithdrawalBatch([record], false), true, "matching completed mint is success");
  for (const state of [undefined, { bridgeStatus: "4", externalTxHash: "mint-hash" }, { bridgeStatus: "3", externalTxHash: "other-hash" }, { bridgeStatus: "2", externalTxHash: "mint-hash" }]) {
    current = state;
    await assert.rejects(bridge.finalizeNativeWithdrawalBatch([record], false), /SNB: bad state/);
  }
  current = { bridgeStatus: "3", externalTxHash: "0xMINT-HASH" };
  t.mock.method(strato, "executeAsRelayer", async () => { throw new Error("SNB: tx hash already set"); });
  assert.equal(await bridge.finalizeNativeWithdrawalBatch([record], false), true);
  const failures: unknown[] = [];
  t.mock.method(processing.processingIssueService, "record", async (_context, error) => { failures.push(error); return {} as any; });
  t.mock.method(processing.processingIssueService, "resolve", async () => {});
  current = { bridgeStatus: "3", externalTxHash: "0xSAFE-HASH" };
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(failures.length, 0, "matching Safe completion must not create a processing failure");
  current = { bridgeStatus: "4", externalTxHash: "safe-hash" };
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(failures.length, 1, "Safe abort must not be treated as completion");
  t.mock.method(strato, "execute", async call => { operatorCalls.push(call); return {} as any; });
  proposalExecution = { status: "rejected" };
  await bridge.queueManualNativeWithdrawalBatch([manual], false);
  assert.equal(failures.length, 2);
  assert.equal((failures[1] as any).issues[0].code, "MANUAL_REVIEW");
  assert.equal((failures[1] as any).issues[0].details.operation, "requestWithdrawalCancellation");
  assert.equal(operatorCalls.length, 0, "rejected Safe mints must not directly unlock STRATO escrow");
  validitySeconds = 10n;
  t.mock.method(mint, "getExistingNativeMintTxHash", async () => null);
  const mintedBeforeExpiry = submitted.mock.callCount();
  const pendingCallsBeforeExpiry = operatorCalls.length;
  await assert.rejects(
    bridge.finalizeNativeWithdrawalBatch([{ ...record, withdrawalId: "508", bridgeStatus: "1" }], false),
    /cancellation is required/,
  );
  assert.equal(operatorCalls.length, pendingCallsBeforeExpiry, "an expired initiated withdrawal must remain user-cancelable");
  await assert.rejects(
    bridge.finalizeNativeWithdrawalBatch([{ ...record, withdrawalId: "509" }], false),
    /governance cancellation is required/,
  );
  assert.equal(submitted.mock.callCount(), mintedBeforeExpiry, "an expired attestation must not submit another mint");
  proposalExecution = { status: "pending" };
  current = { bridgeStatus: "2" };
  await bridge.queueManualNativeWithdrawalBatch([{ ...manual, withdrawalId: "510", nativeMintProposalHash: "b".repeat(64) }], false);
  assert.equal((failures.at(-1) as any).issues[0].code, "MANUAL_REVIEW");
  assert.match((failures.at(-1) as any).message, /Safe nonce must be cleared by owners/);
  assert.equal(operatorCalls.length, 0, "an expired manual proposal must not be replaced");
  proposalExecution = { status: "executed", txHash: "safe-hash" };
  confirmed = true;
  t.mock.method(strato, "executeAsRelayer", async () => ({} as any));
  const failuresBeforeExecuted = failures.length;
  await bridge.queueManualNativeWithdrawalBatch([{ ...manual, withdrawalId: "512", nativeMintProposalHash: "c".repeat(64) }], false);
  assert.equal(failures.length, failuresBeforeExecuted, "an executed mint must finalize even when Cirrus still shows the old status");
  validitySeconds = 10n ** 9n;
  const { processingKey } = await import("../utils/processingIssues");
  const rejected = { ...record, withdrawalId: "511" };
  t.mock.method(processing.processingIssueService, "snapshot", async () => ({
    records: {
      [processingKey(processing.withdrawalProcessingContext("native", rejected))]: {
        issues: [{ code: "MANUAL_REVIEW", details: { operation: "requestWithdrawalCancellation", reason: "Native verifier policy rejects instant execution" } }],
      },
    },
  }) as any);
  const callsBeforePolicy = submitted.mock.callCount();
  await assert.rejects(bridge.finalizeNativeWithdrawalBatch([rejected], false), /rejected by verifiers/);
  assert.equal(submitted.mock.callCount(), callsBeforePolicy, "a recorded verifier rejection must not mint again");

  current = { bridgeStatus: "2" };
  proposed.mock.mockImplementation(async () => "proposal-hash");
  const failuresBeforeReference = failures.length;
  await bridge.queueManualNativeWithdrawalBatch([{ ...manual, withdrawalId: "520", nativeMintProposalHash: "" }], false);
  assert.equal(failures.length, failuresBeforeReference + 1);
  assert.match((failures.at(-1) as Error).message, /not a 32-byte hash/, "a malformed proposal reference is never recorded on STRATO");

  t.mock.method(JsonRpcProvider.prototype, "getBlock", async () => ({ timestamp: 1802 } as any));
  await assert.rejects(
    bridge.finalizeNativeWithdrawalBatch([{ ...record, withdrawalId: "521", bridgeStatus: "1" }], false),
    /cancellation is required/,
    "an instant attestation expires 30 minutes after notBefore whatever the bridge allows",
  );
});

test("verification binds every native route intent field and selects the correct redemption in multi-log receipts", async (t) => {
  const rpc = await import("./rpcService");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const { verifyNativeRedemptionsBatch } = await import("./nativeVerificationService");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  const event = log(true, 2);
  let receipt: any = { status: "0x1", blockNumber: "0x64", transactionHash: event.transactionHash, blockHash: `0x${"b".repeat(64)}`, logs: [log(false), event] };
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 112);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => receipt.blockHash);
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[event.transactionHash, receipt]]));
  const deposit = { ...parseNativeDepositLog(1, event)!, depositId: "native:2", bridgeStatus: "1", stratoToken: address("7"), requestedAt: "1", timestamp: "1" };
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).get(deposit.depositId), true);
  for (const mutation of [
    { actionToken: address("8") }, { minFinalOut: "94" }, { stratoRecipient: address("8") },
    { stratoTokenAmount: "101" }, { externalRedemptionId: "3" }, { representationToken: address("8") },
    { externalSender: address("8") }, { externalBridge: address("8") }, { actionToken: undefined, minFinalOut: undefined },
  ]) {
    assert.equal((await verifyNativeRedemptionsBatch([{ ...deposit, ...mutation }])).get(deposit.depositId), false);
  }
  receipt = { ...receipt, status: "0x0" };
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).get(deposit.depositId), false);
});


test("native settlement uses verified intent for fresh steps, retries transport failures and falls back only on deterministic quote failure", async (t) => {
  const { config } = await import("../config");
  const previous = config.nativeBridge.address;
  config.nativeBridge.address = address("9");
  t.after(() => { config.nativeBridge.address = previous; });
  const strato = await import("../utils/stratoHelper");
  const quotes = await import("./routeQuoteService");
  const vouchers = await import("./voucherService");
  const attestations = await import("./settlementAttestationService");
  const service = await import("./bridgeService");
  const calls: any[] = [], recipients: string[][] = [];
  t.mock.method(strato, "execute", async (input: any) => {
    calls.push(...(Array.isArray(input) ? input : [input]));
    return { status: "Success", hash: "settled" } as any;
  });
  const relayer = t.mock.method(strato, "executeAsRelayer", async () => { throw new Error("cursor must use operator"); });
  t.mock.method(vouchers, "mintVouchersForDeposits", async (users: string[]) => { recipients.push(users); });
  let attestationError = "";
  t.mock.method(attestations, "attestNativeDeposit", async () => {
    if (attestationError) throw new Error(attestationError);
  });
  let failure = "";
  const steps = [{ action: "SAVE", target: address("4"), tokenIn: address("7"), tokenOut: address("4"), minAmountOut: "95", parameter1: "0", parameter2: "0", direction: false, factoryPoolIndex: "0" }];
  t.mock.method(quotes, "fetchRouteSteps", async (input: any) => {
    assert.deepEqual(input, { tokenIn: address("7"), tokenOut: address("4"), amountIn: "100", minFinalOut: "95" });
    if (failure) throw new Error(failure);
    return steps;
  });
  const parsed = (await import("../utils/nativeRedemption")).parseNativeDepositLog(1, log(true))!;
  await service.recordNativeDepositBatch([parsed]);
  assert.equal(calls[0].method, "recordDepositWithRoute");
  assert.equal(calls[0].args.actionToken, address("4"));
  assert.equal(calls[0].args.minFinalOut, "95");
  await service.advanceNativeRedemptionCursor(1, address("5"), 100);
  assert.equal(calls[1].method, "advanceRedemptionLastProcessedBlock");
  assert.equal(relayer.mock.callCount(), 0);
  const deposit = { ...parsed, depositId: "native1", stratoToken: address("7"), verified: true };
  attestationError = "native verifier quorum unavailable";
  await assert.rejects(
    service.confirmNativeDepositBatch([deposit]),
    /native verifier quorum unavailable/,
  );
  assert.equal(calls.length, 2, "custody cannot move before verifier quorum");
  attestationError = "";
  await service.confirmNativeDepositBatch([deposit]);
  assert.equal(calls[2].method, "confirmDepositWithRoute");
  assert.deepEqual(calls[2].args.steps, steps);
  failure = "network timeout";
  await assert.rejects(service.confirmNativeDepositBatch([deposit]), /network timeout/);
  assert.equal(calls.length, 3);
  assert.equal(recipients.length, 1);
  failure = "No executable route";
  await service.confirmNativeDepositBatch([deposit]);
  assert.equal(calls[3].method, "confirmDepositFallback");
  assert.equal(calls[3].args.steps, undefined);
  await service.confirmNativeDepositBatch([{ ...deposit, actionToken: address("0"), minFinalOut: "0" }]);
  assert.equal(calls[4].method, "confirmDeposit");
  assert.equal(calls[4].args.steps, undefined);
});

test("native verification defers disputed, missing and immature receipts without manual review", async t => {
  const rpc = await import("./rpcService");
  const { verifyNativeRedemptionsBatch } = await import("./nativeVerificationService");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  const event = log(true, 2);
  const deposit = { ...parseNativeDepositLog(1, event)!, depositId: "native:2", bridgeStatus: "1",
    stratoToken: address("7"), requestedAt: "1", timestamp: "1" };
  const valid = { status: "0x1", blockNumber: "0x64", transactionHash: event.transactionHash, blockHash: `0x${"b".repeat(64)}`, logs: [event] };
  let receipt: any = valid, head = 111, finalized = 112, canonicalHash = valid.blockHash;
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[event.transactionHash, receipt]]));
  t.mock.method(rpc, "getVerificationBlockNumber", async () => head);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => finalized);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => canonicalHash);
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).has(deposit.depositId), false);
  head = 112;
  finalized = 99;
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).has(deposit.depositId), false);
  finalized = 112;
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).get(deposit.depositId), true);
  canonicalHash = `0x${"c".repeat(64)}`;
  const inconsistent = await verifyNativeRedemptionsBatch([deposit]);
  assert.equal(inconsistent.has(deposit.depositId), false);
  assert.deepEqual(inconsistent.dependencyFailures[0].depositIds, [deposit.depositId]);
  canonicalHash = valid.blockHash;
  for (const pending of [undefined, { ...valid, __rpcDisagreement: true },
    { ...valid, blockNumber: undefined }, { ...valid, blockNumber: "invalid" }, { ...valid, blockNumber: "0xffff" }]) {
    receipt = pending;
    assert.equal((await verifyNativeRedemptionsBatch([deposit])).has(deposit.depositId), false);
  }
  receipt = { ...valid, status: "0x0" };
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).get(deposit.depositId), false);
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "0";
  assert.equal((await verifyNativeRedemptionsBatch([deposit])).dependencyFailures.length, 1);
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
});

test("native verification skips immature block reads and isolates mature block outages", async t => {
  const rpc = await import("./rpcService");
  const { verifyNativeRedemptionsBatch } = await import("./nativeVerificationService");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  const inputs = [
    { id: 2, tx: `0x${"6".repeat(64)}`, block: 100 },
    { id: 3, tx: `0x${"7".repeat(64)}`, block: 99 },
    { id: 4, tx: `0x${"8".repeat(64)}`, block: 110 },
  ].map(({ id, tx, block }) => {
    const event = { ...log(true, id), transactionHash: tx };
    return {
      deposit: {
        ...parseNativeDepositLog(1, event)!,
        depositId: `native:${id}`,
        bridgeStatus: "1",
        stratoToken: address("7"),
        requestedAt: "1",
        timestamp: "1",
      },
      receipt: {
        status: "0x1",
        blockNumber: `0x${block.toString(16)}`,
        transactionHash: tx,
        blockHash: `0x${String(id).repeat(64)}`,
        logs: [event],
      },
    };
  });
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () =>
    new Map(inputs.map(({ receipt }) => [receipt.transactionHash, receipt])));
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 112);
  const reads: number[] = [];
  t.mock.method(rpc, "getVerifiedBlockHash", async (_chainId, blockNumber) => {
    reads.push(blockNumber);
    if (blockNumber === 99) throw new Error("RPC unavailable");
    return inputs.find(({ receipt }) => Number(BigInt(receipt.blockNumber)) === blockNumber)!.receipt.blockHash;
  });

  const result = await verifyNativeRedemptionsBatch(inputs.map(({ deposit }) => deposit));
  assert.equal(result.get("native:2"), true);
  assert.equal(result.has("native:3"), false);
  assert.equal(result.has("native:4"), false);
  assert.deepEqual(reads.sort((a, b) => a - b), [99, 100]);
  assert.deepEqual(result.dependencyFailures.map((failure) => failure.depositIds), [["native:3"]]);
});

test("native confirmation head uses the slowest RPC and fails closed on bad heads", async t => {
  const { getVerificationBlockNumber } = await import("./rpcService");
  const { fetch } = await import("../utils/api");
  process.env.CHAIN_1_RPC_URL = "https://first.test";
  process.env.CHAIN_1_VERIFICATION_RPC_URLS = "https://second.test";
  let second: any = { result: "0x6e" };
  t.mock.method(fetch, "post", async (url: string) => url.includes("first") ? { result: "0x70" } : second);
  assert.equal(await getVerificationBlockNumber(1), 110);
  for (const bad of [{ error: { message: "unavailable" } }, { result: null }, { result: "invalid" },
    { result: "0x20000000000000" }]) {
    second = bad;
    await assert.rejects(getVerificationBlockNumber(1));
  }
});

test("runtime finality rejects conflicting finalized hashes at the reported height", async t => {
  const { getFinalizedBlockNumber } = await import("./rpcService");
  const { fetch } = await import("../utils/api");
  process.env.CHAIN_1_RPC_URL = "https://first.test";
  process.env.CHAIN_1_VERIFICATION_RPC_URLS = "https://second.test";
  t.mock.method(fetch, "post", async (url: string, request: any) => {
    if (request.method === "eth_blockNumber") return { result: "0x20" };
    if (request.params[0] === "finalized") {
      return { result: {
        number: "0x1f",
        hash: `0x${(url.includes("first") ? "1" : "2").repeat(64)}`,
      } };
    }
    return { result: {
      number: request.params[0],
      hash: `0x${"3".repeat(64)}`,
    } };
  });
  await assert.rejects(getFinalizedBlockNumber(1), /not canonical/);
});

test("native polling neither settles nor sends immature evidence to review", async t => {
  const cirrus = await import("./cirrusService");
  const verification = await import("./nativeVerificationService");
  const bridge = await import("./bridgeService");
  const { startNativeDepositInitiatedPolling } = await import("../polling/stratoPolling");
  const settled: string[] = [], reviewed: string[] = [];
  const entries = ["pending", "valid", "invalid"].map(depositId => ({ depositId, bridgeStatus: "1", externalChainId: "1" }));
  t.mock.method(cirrus, "getNativeDepositsByStatus", async (status: string) => status === "1" ? entries as any : []);
  t.mock.method(verification, "verifyNativeRedemptionsBatch", async () => new Map([["valid", true], ["invalid", false]]));
  t.mock.method(bridge, "confirmNativeDepositBatch", async rows => { settled.push(...rows.map(row => row.depositId)); });
  t.mock.method(bridge, "reviewNativeDepositBatch", async rows => { reviewed.push(...rows.map(row => row.depositId)); });
  const finished = new Promise<void>(resolve => t.mock.method(globalThis, "setTimeout", (() => { resolve(); return 0; }) as any));
  startNativeDepositInitiatedPolling();
  await finished;
  assert.deepEqual(settled, ["valid"]);
  assert.deepEqual(reviewed, ["invalid"]);
});

test("native polling reports verification dependencies and marks health failed after healthy work", async t => {
  const cirrus = await import("./cirrusService");
  const verification = await import("./nativeVerificationService");
  const bridge = await import("./bridgeService");
  const issues = await import("./processingIssueService");
  const { healthMonitor } = await import("../utils/healthMonitor");
  const { startNativeDepositInitiatedPolling } = await import("../polling/stratoPolling");
  const entries = ["blocked", "valid"].map(depositId => ({
    depositId,
    bridgeStatus: "1",
    externalChainId: "1",
    externalTxHash: `0x${(depositId === "valid" ? "6" : "7").repeat(64)}`,
    stratoToken: address("7"),
  }));
  const settled: string[] = [], recorded: any[] = [];
  t.mock.method(cirrus, "getNativeDepositsByStatus", async (status: string) => status === "1" ? entries as any : []);
  t.mock.method(verification, "verifyNativeRedemptionsBatch", async () => Object.assign(
    new Map([["valid", true]]),
    { dependencyFailures: [{
      externalChainId: 1,
      depositIds: ["blocked"],
      error: new Error("RPC unavailable"),
    }] },
  ));
  t.mock.method(bridge, "confirmNativeDepositBatch", async rows => {
    settled.push(...rows.map(row => row.depositId));
  });
  t.mock.method(issues.processingIssueService, "record", async (context, error) => {
    recorded.push({ context, error });
  });
  const finished = new Promise<void>(resolve => t.mock.method(globalThis, "setTimeout", (() => {
    resolve();
    return 0;
  }) as any));
  startNativeDepositInitiatedPolling();
  await finished;
  assert.deepEqual(settled, ["valid"]);
  assert.equal(recorded[0].context.reference, "blocked");
  assert.equal(recorded[0].error.issues[0].code, "DEPENDENCY_UNAVAILABLE");
  assert.equal(healthMonitor.snapshot().checks.startNativeDepositInitiatedPolling, "failed");
});

let nativeCursorState = { lastProcessedBlock: 1, depositsPaused: true };
let nativeCursorAdvances: { chainId: number; bridge: string; block: number }[] = [];
let nativeCursorRewindEvent = false;
let nativeScanMaxWindows = 1;

test.beforeEach(async (t: any) => {
  const cirrus = await import("./cirrusService");
  const config = await import("../config");
  nativeCursorState = { lastProcessedBlock: 1, depositsPaused: true };
  nativeCursorAdvances = [];
  nativeCursorRewindEvent = false;
  nativeScanMaxWindows = 1;
  process.env.NATIVE_REPRESENTATION_BRIDGE_DEPLOYMENT_BLOCK = "1";
  t.mock.method(config, "getNativeScanMaxWindowsPerPoll", () => nativeScanMaxWindows);
  t.mock.method(cirrus, "getNativeRedemptionCursorState", async () => ({ ...nativeCursorState }));
  t.mock.method(cirrus, "hasNativeRedemptionCursorRewind", async () => nativeCursorRewindEvent);
});

test("native discovery scans and advances only through the confirmed head", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { startNativeRedemptionPolling } = await import("../polling/nativeRedemptionPolling");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(cirrus, "getNativeRedemptionChainIds", async () => [1]);
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  t.mock.method(cursor, "getCheckpoint", async () => ({ block: 98, reconciliationBlock: 0 }));
  t.mock.method(rpc, "getVerifiedBlockHash", async () => "0x" + "a".repeat(64));
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  const logs = t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => { assert.ok(from === 35 || from === 1); assert.equal(to, 100); return []; });
  const updates = t.mock.method(cursor, "saveCheckpoint", async (_chain, state) => { assert.equal(state.block, 100); });
  const finished = new Promise<void>(resolve => t.mock.method(globalThis, "setTimeout", (() => {
    resolve(); return 0;
  }) as any));
  startNativeRedemptionPolling();
  await finished;
  assert.equal(logs.mock.callCount(), 2);
  assert.equal(updates.mock.callCount(), 2, "forward and audit progress commit independently");
});

test("native discovery preserves a checkpoint ahead of the confirmed head", async t => {
  const rpc = await import("./rpcService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  t.mock.method(cursor, "getCheckpoint", async () => ({ block: 101, reconciliationBlock: 0 }));
  const logs = t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  const updates = t.mock.method(cursor, "saveCheckpoint", async () => undefined);
  await assert.rejects(pollChainNativeRedemptions(1), /checkpoint 101 is ahead of confirmed head 100/);
  assert.equal(logs.mock.callCount(), 0);
  assert.equal(updates.mock.callCount(), 0);
});

test("native discovery fails closed until the on-chain cursor is initialized", async t => {
  const rpc = await import("./rpcService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  nativeCursorState = { lastProcessedBlock: 0, depositsPaused: false };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  t.mock.method(cursor, "getCheckpoint", async () => ({ block: 0, reconciliationBlock: 0 }));
  const logs = t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  await assert.rejects(pollChainNativeRedemptions(1), /cursor is not initialized/);
  assert.equal(logs.mock.callCount(), 0);
});

test("native discovery accepts a paused owner rewind and skips cursor writes", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  nativeCursorState = { lastProcessedBlock: 1000, depositsPaused: true };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 4012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 4000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const ranges: number[][] = [];
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => { ranges.push([from, to]); return []; });
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  let state: import("../types").NativeScanCheckpoint = {
    block: 3000, hash, reconciliationBlock: 1, bridge: address("5"),
    lastObservedOnchainBlock: 3000,
  };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.deepEqual(ranges[0], [937, 2936]);
  assert.equal(state.lastObservedOnchainBlock, 1000);
  assert.equal(nativeCursorAdvances.length, 0, "paused scanning must not send a heartbeat cursor write");
});

test("native discovery ignores an unpaused stale lower cursor read", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  nativeCursorState = { lastProcessedBlock: 1000, depositsPaused: false };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 4012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 4000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const ranges: number[][] = [];
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => { ranges.push([from, to]); return []; });
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  let state: import("../types").NativeScanCheckpoint = {
    block: 3000, hash, reconciliationBlock: 1, bridge: address("5"),
    lastObservedOnchainBlock: 3000, lastOnchainCursorUpdatedAt: Date.now(),
  };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.deepEqual(ranges[0], [2937, 4000]);
  assert.equal(state.lastObservedOnchainBlock, 3000);
});

test("native discovery accepts an event-backed owner rewind after unpause", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  nativeCursorState = { lastProcessedBlock: 1000, depositsPaused: false };
  nativeCursorRewindEvent = true;
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 4012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 4000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const ranges: number[][] = [];
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => { ranges.push([from, to]); return []; });
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  let state: import("../types").NativeScanCheckpoint = {
    block: 3000, hash, reconciliationBlock: 1, bridge: address("5"),
    lastObservedOnchainBlock: 3000, lastOnchainCursorUpdatedAt: Date.now(),
  };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.deepEqual(ranges[0], [937, 2936]);
  assert.equal(state.lastObservedOnchainBlock, 1000);
});

test("native discovery bounds catch-up and heartbeats the safe cursor", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  nativeCursorState = { lastProcessedBlock: 1, depositsPaused: false };
  nativeScanMaxWindows = 30;
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 100012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const scans = t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  t.mock.method(bridge, "advanceNativeRedemptionCursor", async (chainId, externalBridge, block) => {
    nativeCursorAdvances.push({ chainId, bridge: externalBridge, block });
    nativeCursorState.lastProcessedBlock = block;
  });
  let state: import("../types").NativeScanCheckpoint = { block: 1, reconciliationBlock: 1 };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.equal(state.block, 58144);
  assert.equal(scans.mock.callCount(), 30);
  assert.deepEqual(nativeCursorAdvances, [{ chainId: 1, bridge: address("5"), block: 58144 }]);
});

test("native rediscovery of an existing redemption waits for the heartbeat", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const hash = "0x" + "a".repeat(64);
  const entry = { ...log(false, 1), blockNumber: "0xbb8", blockHash: hash };
  nativeCursorState = { lastProcessedBlock: 1, depositsPaused: false };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 3012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 3000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) =>
    from <= 3000 && to >= 3000 ? [entry] : []);
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => [parseNativeDepositLog(1, entry)!]);
  const record = t.mock.method(bridge, "recordNativeDepositBatch", async () => undefined);
  let state: import("../types").NativeScanCheckpoint = {
    block: 3000, hash, reconciliationBlock: 1, bridge: address("5"),
    lastObservedOnchainBlock: 1,
  };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.equal(record.mock.callCount(), 0);
  assert.equal(nativeCursorAdvances.length, 0);
});

test("native malformed logs are durable, clamp only the on-chain cursor, and remain retryable after reconciliation", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { processingIssueService } = await import("./processingIssueService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  const malformed = { ...log(false, 1), blockNumber: "0x64", blockHash: hash, data: "0x" };
  const valid = { ...log(false, 2), blockNumber: "0xc8", blockHash: hash };
  nativeCursorState = { lastProcessedBlock: 1, depositsPaused: false };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 3012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 3000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) =>
    [malformed, valid].filter(entry => Number(BigInt(entry.blockNumber)) >= from && Number(BigInt(entry.blockNumber)) <= to));
  const known: any[] = [];
  const writeOrder: string[] = [];
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => known);
  t.mock.method(bridge, "recordNativeDepositBatch", async entries => { known.push(entries[0]); });
  t.mock.method(bridge, "advanceNativeRedemptionCursor", async (chainId, externalBridge, block) => {
    writeOrder.push(`advance:${block}`);
    nativeCursorAdvances.push({ chainId, bridge: externalBridge, block });
    nativeCursorState.lastProcessedBlock = block;
  });
  let state: import("../types").NativeScanCheckpoint = { block: 1, reconciliationBlock: 1 };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => {
    writeOrder.push(`save:${next.quarantinedLogs?.length || 0}`);
    state = next;
  });

  await pollChainNativeRedemptions(1);
  assert.equal(state.block, 2000, "local discovery continues beyond malformed evidence");
  assert.equal(state.quarantinedLogs?.length, 1);
  assert.deepEqual(known.map(entry => entry.externalRedemptionId), ["2"]);
  assert.equal(nativeCursorAdvances.at(-1)?.block, 99, "unresolved raw evidence clamps the on-chain cursor");
  const quarantineIssues = await processingIssueService.list("active", 0, 10);
  assert.equal(quarantineIssues.total, 1,
    "unresolved quarantine raises a durable processing issue");
  assert.equal(quarantineIssues.items[0].issues[0].code, "QUARANTINE_REVIEW");
  assert.ok(writeOrder.indexOf("save:1") < writeOrder.indexOf("advance:99"),
    "quarantine and local progress are durable before the on-chain cursor");

  state.quarantinedLogs![0].history.push({
    id: "reconciliation", status: "reconciled", at: Date.now(), actor: "operator", reason: "not a redemption",
  });
  state.lastOnchainCursorUpdatedAt = 0;
  await pollChainNativeRedemptions(1);
  assert.equal(nativeCursorAdvances.at(-1)?.block, 3000, "reconciliation releases only the cursor clamp");
  assert.equal(state.quarantinedLogs?.[0].history.some(status => status.status === "replayed"), false,
    "reconciled malformed evidence remains available for retry");
  assert.equal((await processingIssueService.list("active", 0, 10)).total, 0,
    "reconciliation clears the quarantine processing issue");
});

test("native quarantine replay survives restart and records newly supported evidence", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const hash = "0x" + "a".repeat(64);
  const evidence = { ...log(false, 7), blockNumber: "0x64", blockHash: hash };
  const raw = {
    address: evidence.address, blockHash: hash, blockNumber: evidence.blockNumber,
    transactionHash: evidence.transactionHash, logIndex: evidence.logIndex,
    topics: evidence.topics, data: evidence.data,
  };
  nativeCursorState = { lastProcessedBlock: 1, depositsPaused: false };
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 3012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 3000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  const recorded = t.mock.method(bridge, "recordNativeDepositBatch", async () => undefined);
  t.mock.method(bridge, "advanceNativeRedemptionCursor", async () => undefined);
  let state: import("../types").NativeScanCheckpoint = {
    block: 3000, hash, reconciliationBlock: 1, bridge: address("5"),
    lastObservedOnchainBlock: 1,
    quarantinedLogs: [{
      id: `${"6".repeat(64)}:7`, block: 100, firstSeenAt: 1, reason: "unsupported",
      log: raw, history: [{ id: "initial", status: "quarantined", at: 1, reason: "unsupported" }],
    }],
  };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  await pollChainNativeRedemptions(1);
  assert.equal(recorded.mock.callCount(), 1);
  assert.equal(state.quarantinedLogs?.[0].history.at(-1)?.status, "replayed");
  assert.deepEqual(state.pendingRedemptions, []);
});

test("native discovery advances past blocked burns and retries them after restart", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { NativeBlockTrackingService, nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const dir = issueTempDir(issuePath(issueTmpdir(), "native-pending-"));
  t.after(() => removeIssueDir(dir, { recursive: true, force: true }));
  const file = issuePath(dir, "cursor.json");
  let journal = new NativeBlockTrackingService(file);
  t.mock.method(cursor, "getCheckpoint", chain => journal.getCheckpoint(chain));
  t.mock.method(cursor, "saveCheckpoint", (chain, state) => journal.saveCheckpoint(chain, state));
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 5012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 5000);
  const hash = "0x" + "a".repeat(64);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const entries = [100, 200, 2500].map((block, index) => ({
    ...log(index === 1, index + 1), blockNumber: `0x${block.toString(16)}`, blockHash: hash,
  }));
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) =>
    entries.filter(entry => Number(BigInt(entry.blockNumber)) >= from && Number(BigInt(entry.blockNumber)) <= to));
  const known: any[] = [];
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => known);
  const recorded: string[] = [];
  let blocked = true;
  t.mock.method(bridge, "recordNativeDepositBatch", async rows => {
    const id = String(rows[0].externalRedemptionId);
    recorded.push(id);
    if (blocked && id === "1") throw new Error("SNB: asset disabled");
    known.push(rows[0]);
  });
  await pollChainNativeRedemptions(1);
  assert.deepEqual(recorded, ["1", "2"]);
  assert.equal((await journal.getCheckpoint(1)).block, 2000);
  assert.equal((await journal.getCheckpoint(1)).pendingRedemptions?.[0].deposit.externalRedemptionId, "1");
  journal = new NativeBlockTrackingService(file);
  await pollChainNativeRedemptions(1);
  assert.deepEqual(recorded, ["1", "2", "3"], "a later-window burn records while the earlier one backs off");
  assert.equal((await journal.getCheckpoint(1)).block, 3936);
  assert.equal((await journal.getCheckpoint(1)).pendingRedemptions?.length, 1);
  blocked = false;
  const retryTime = Date.now() + 5 * 60_000;
  t.mock.method(Date, "now", () => retryTime);
  await pollChainNativeRedemptions(1);
  assert.deepEqual(recorded, ["1", "2", "3", "1"], "the persisted old burn retries outside discovery windows");
  assert.equal((await journal.getCheckpoint(1)).block, 5000);
  assert.deepEqual((await journal.getCheckpoint(1)).pendingRedemptions, []);
});

test("a conflicting historical redemption stays pending without stopping later discovery", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const hash = "0x" + "a".repeat(64);
  let state: import("../types").NativeScanCheckpoint = { block: 3000, hash, reconciliationBlock: 0 };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next; });
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 5012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 5000);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const old = { ...log(false, 1), blockNumber: "0x64", blockHash: hash };
  const later = { ...log(false, 2), blockNumber: "0xfa0", blockHash: hash };
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) =>
    [old, later].filter(entry => Number(BigInt(entry.blockNumber)) >= from && Number(BigInt(entry.blockNumber)) <= to));
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => [{
    ...parseNativeDepositLog(1, old), stratoRecipient: address("9"),
  }] as any);
  const recorded = t.mock.method(bridge, "recordNativeDepositBatch", async () => undefined);
  await pollChainNativeRedemptions(1);
  assert.equal(state.block, 4936);
  assert.equal(state.reconciliationBlock, 2001);
  assert.equal(recorded.mock.callCount(), 1);
  assert.equal(String(recorded.mock.calls[0].arguments[0]![0].externalRedemptionId), "2");
  assert.equal(state.pendingRedemptions?.[0].deposit.externalRedemptionId, "1");
});

test("pending native burns reject stale reorg evidence and survive a failed checkpoint write", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const hash = "0x" + "a".repeat(64);
  const deposit = parseNativeDepositLog(1, log(false))!;
  let state: import("../types").NativeScanCheckpoint = { block: 3000, hash, reconciliationBlock: 0,
    pendingRedemptions: [{ deposit, block: 100, blockHash: hash }] };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  let writable = true;
  t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => {
    if (!writable) throw new Error("journal write failed");
    state = next;
  });
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 5012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 5000);
  let canonical = false;
  t.mock.method(rpc, "getVerifiedBlockHash", async (_chain, block) =>
    block === 100 && !canonical ? "0x" + "b".repeat(64) : hash);
  t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => []);
  const recorded = t.mock.method(bridge, "recordNativeDepositBatch", async () => undefined);
  await pollChainNativeRedemptions(1);
  assert.equal(recorded.mock.callCount(), 0, "stale pending evidence cannot record a redemption");
  assert.equal(state.block, 4936, "a stale burn does not freeze other discovery");
  assert.equal(state.pendingRedemptions?.length, 1);
  canonical = true;
  writable = false;
  const saved = JSON.stringify(state);
  const retryTime = Date.now() + 5 * 60_000;
  t.mock.method(Date, "now", () => retryTime);
  await assert.rejects(pollChainNativeRedemptions(1), /journal write failed/);
  assert.equal(recorded.mock.callCount(), 1);
  assert.equal(JSON.stringify(state), saved, "a failed write preserves the saved cursor and pending observation");
});

test("native forward and historical progress commit independently through scan and write failures", async t => {
  for (const failure of ["malformed history", "audit disagreement", "audit write", "forward disagreement"]) {
    await t.test(failure, async t => {
      const rpc = await import("./rpcService");
      const cirrus = await import("./cirrusService");
      const bridge = await import("./bridgeService");
      const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
      const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
      const { healthMonitor } = await import("../utils/healthMonitor");
      const hash = "0x" + "a".repeat(64);
      let state: import("../types").NativeScanCheckpoint = { block: 3000, hash, reconciliationBlock: 0 };
      const commits: import("../types").NativeScanCheckpoint[] = [];
      t.mock.method(cursor, "getCheckpoint", async () => state);
      t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => {
        if (failure === "audit write" && next.reconciliationBlock === 2001) throw new Error("audit write failed");
        commits.push(next); state = next;
      });
      process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
      process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
      t.mock.method(rpc, "isChainConfigured", () => true);
      t.mock.method(rpc, "getVerificationBlockNumber", async () => 7012);
      t.mock.method(rpc, "getFinalizedBlockNumber", async () => 7000);
      t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
      const old = { ...log(false, 1), blockNumber: "0x64", blockHash: hash };
      const fresh = [4000, 6000].map((block, index) => ({ ...log(false, index + 2),
        blockNumber: `0x${block.toString(16)}`, blockHash: hash }));
      t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => {
        if (from === 1 && failure === "audit disagreement") throw new Error("audit RPC disagreement");
        if (from > 1 && failure === "forward disagreement") throw new Error("forward RPC disagreement");
        if (from === 1 && failure === "malformed history") return [{ ...old, data: "0x" }];
        return [old, ...fresh].filter(entry => Number(BigInt(entry.blockNumber)) >= from && Number(BigInt(entry.blockNumber)) <= to);
      });
      const known: any[] = [];
      t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => known);
      t.mock.method(bridge, "recordNativeDepositBatch", async entries => { known.push(entries[0]); });
      if (failure === "malformed history") {
        await pollChainNativeRedemptions(1);
        assert.equal(state.block, 4936);
        assert.equal(state.quarantinedLogs?.length, 1);
        assert.equal(state.quarantinedLogs?.[0].block, 100);
        assert.deepEqual(known.map(entry => entry.externalRedemptionId), ["2"],
          "a malformed old log does not block a later valid redemption");
        assert.equal(healthMonitor.snapshot().checks["nativeRedemptionAudit:1"], "ok");
        return;
      }
      await assert.rejects(pollChainNativeRedemptions(1), /redemption log|disagreement|audit write failed/);
      if (failure === "forward disagreement") {
        assert.equal(state.block, 3000);
        assert.equal(state.reconciliationBlock, 2001);
        assert.deepEqual(known.map(entry => entry.externalRedemptionId), ["1"]);
        assert.equal(healthMonitor.snapshot().checks["nativeRedemptionForward:1"], "failed");
        assert.equal(healthMonitor.snapshot().checks["nativeRedemptionAudit:1"], "ok");
      } else {
        assert.equal(commits[0].block, 4936, "forward discovery is durable before the audit fails");
        assert.equal(commits[0].pendingRedemptions?.[0].deposit.externalRedemptionId, "2");
        assert.equal(state.reconciliationBlock, 1);
        assert.equal(healthMonitor.snapshot().checks["nativeRedemptionForward:1"], "ok");
        assert.equal(healthMonitor.snapshot().checks["nativeRedemptionAudit:1"], "failed");
        await assert.rejects(pollChainNativeRedemptions(1), /redemption log|disagreement|audit write failed/);
        assert.equal(state.block, 6872, "persistent audit failure cannot pin subsequent forward windows");
        assert.ok(known.some(entry => entry.externalRedemptionId === "3"));
      }
    });
  }
});

test("native polling discovers native-only and disabled routes and drains retained journal chains", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const api = await import("../utils/api");
  const config = await import("../config");
  const bridge = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { startNativeRedemptionPolling } = await import("../polling/nativeRedemptionPolling");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const hash = "0x" + "a".repeat(64);
  const retained = parseNativeDepositLog(10, { ...log(false, 10), address: address("7") })!;
  await cursor.saveCheckpoint(10, { block: 100, hash, bridge: address("7"), reconciliationBlock: 0,
    pendingRedemptions: [{ deposit: retained, block: 90, blockHash: hash }] });
  let routes = [{ key: address("1"), key2: "1", value: { enabled: false } },
    { key: address("2"), key2: "8453", value: { enabled: true } }];
  t.mock.method(api.cirrus, "get", async (path: string, { params }: any) => {
    assert.equal(path, "/BlockApps-StratoNativeBridge-assets");
    assert.equal(params["value->>enabled"], undefined);
    return params.offset === 0 ? routes : [];
  });
  const eab = t.mock.method(cirrus, "getEnabledChains", async () => { throw new Error("EAB must not control native discovery"); });
  t.mock.method(config, "getNativeRepresentationBridgeAddress", chain => Number(chain) === 10 ? address("7") : address("5"));
  t.mock.method(config, "getDepositConfirmationPolicy", () => 12);
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => hash);
  const scanned = new Set<number>();
  t.mock.method(rpc, "getVerifiedNativeLogs", async (chain, from, to) => {
    scanned.add(chain);
    return chain === 1 && from <= 100 && to >= 100 ? [{ ...log(false, 1), blockNumber: "0x64", blockHash: hash }] : [];
  });
  const known: any[] = [];
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async (chain) => known.filter(entry => entry.externalChainId === chain));
  let disabled = true;
  t.mock.method(bridge, "recordNativeDepositBatch", async entries => {
    if (entries[0].externalChainId === 1 && disabled) throw new Error("SNB: asset disabled");
    known.push(entries[0]);
  });
  let rerun!: () => Promise<void>;
  const finished = new Promise<void>(resolve => t.mock.method(globalThis, "setTimeout", ((run: any) => {
    rerun = run; resolve(); return 0;
  }) as any));
  startNativeRedemptionPolling();
  await finished;
  assert.deepEqual([...scanned].sort((a, b) => a - b), [1, 10, 8453]);
  assert.equal(eab.mock.callCount(), 0);
  assert.equal((await cursor.getCheckpoint(1)).pendingRedemptions?.length, 1, "disabled-route burns remain durable");
  assert.deepEqual((await cursor.getCheckpoint(10)).pendingRedemptions, [], "a journal-only chain continues recovery");
  routes = [];
  scanned.clear();
  disabled = false;
  const retryTime = Date.now() + 5 * 60_000;
  t.mock.method(Date, "now", () => retryTime);
  await rerun();
  assert.deepEqual([...scanned].sort((a, b) => a - b), [1, 10, 8453], "route removal cannot abandon retained chain history");
  assert.deepEqual((await cursor.getCheckpoint(1)).pendingRedemptions, []);
  assert.equal(known.filter(entry => entry.externalChainId === 1).length, 1);
});

test("missing native recovery configuration fails polling health and recovers after restoration", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const config = await import("../config");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { healthMonitor } = await import("../utils/healthMonitor");
  const { startNativeRedemptionPolling } = await import("../polling/nativeRedemptionPolling");
  t.mock.method(cirrus, "getNativeRedemptionChainIds", async () => []);
  t.mock.method(cursor, "getChainIds", async () => [10]);
  let representation: string | undefined;
  let rpcConfigured = true;
  t.mock.method(config, "getNativeRepresentationBridgeAddress", () => representation);
  t.mock.method(config, "getDepositConfirmationPolicy", () => 12);
  t.mock.method(rpc, "isChainConfigured", () => rpcConfigured);
  const head = t.mock.method(rpc, "getVerificationBlockNumber", async () => 112);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 100);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => "0x" + "a".repeat(64));
  t.mock.method(rpc, "getVerifiedNativeLogs", async () => []);
  let rerun!: () => Promise<void>;
  const finished = new Promise<void>(resolve => t.mock.method(globalThis, "setTimeout", ((run: any) => {
    rerun = run; resolve(); return 0;
  }) as any));
  startNativeRedemptionPolling();
  await finished;
  assert.equal(healthMonitor.snapshot().checks.nativeRedemptions, "failed");
  assert.equal(head.mock.callCount(), 0);
  representation = address("0");
  await rerun();
  assert.equal(healthMonitor.snapshot().checks.nativeRedemptions, "failed");
  assert.equal(head.mock.callCount(), 0);
  representation = address("5");
  rpcConfigured = false;
  await rerun();
  assert.equal(healthMonitor.snapshot().checks.nativeRedemptions, "failed");
  assert.equal(head.mock.callCount(), 0);
  rpcConfigured = true;
  await rerun();
  assert.equal(healthMonitor.snapshot().checks.nativeRedemptions, "ok");
  assert.equal(head.mock.callCount(), 1);
});

// Exercise real persistence with a fresh journal for each test.
test.beforeEach(async (t: any) => {
  const { ProcessingIssueService, processingIssueService } = await import("../services/processingIssueService");
  const directory = issueTempDir(issuePath(issueTmpdir(), "processing-test-"));
  const isolated = new ProcessingIssueService(issuePath(directory, "issues.json"));
  for (const method of ["snapshot", "due", "record", "resolve"] as const) {
    t.mock.method(processingIssueService, method, isolated[method].bind(isolated) as any);
  }
  const { NativeBlockTrackingService, nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const journal = new NativeBlockTrackingService(issuePath(directory, "cursor.json"));
  t.mock.method(cursor, "getCheckpoint", journal.getCheckpoint.bind(journal));
  t.mock.method(cursor, "getChainIds", journal.getChainIds.bind(journal));
  t.mock.method(cursor, "saveCheckpoint", journal.saveCheckpoint.bind(journal));
  t.after(() => removeIssueDir(directory, { recursive: true, force: true }));
});

test("native journal migrates numeric cursors, survives restart and rejects corruption", async t => {
  const { NativeBlockTrackingService } = await import("./nativeBlockTrackingService");
  const { writeFile, readFile } = await import("node:fs/promises");
  const dir = issueTempDir(issuePath(issueTmpdir(), "native-cursor-"));
  t.after(() => removeIssueDir(dir, { recursive: true, force: true }));
  const file = issuePath(dir, "cursor.json");
  await writeFile(file, '{"1":98}');
  const service = new NativeBlockTrackingService(file);
  assert.deepEqual(await service.getCheckpoint(1), { block: 98, reconciliationBlock: 0 });
  const checkpoint = { block: 100, hash: "0x" + "a".repeat(64), reconciliationBlock: 20, bridge: address("5") };
  await Promise.all([service.saveCheckpoint(1, checkpoint), service.saveCheckpoint(2, { ...checkpoint, block: 200 })]);
  const restarted = new NativeBlockTrackingService(file);
  assert.deepEqual(await restarted.getCheckpoint(1), checkpoint);
  assert.equal((await restarted.getCheckpoint(2)).block, 200);
  assert.deepEqual(await restarted.getChainIds(), [1, 2]);
  assert.equal(Object.keys(JSON.parse(await readFile(file, "utf8"))).length, 2);
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  const pending = { deposit: parseNativeDepositLog(1, log(false))!, block: 100, blockHash: checkpoint.hash };
  await service.saveCheckpoint(1, { ...checkpoint, pendingRedemptions: [pending] });
  assert.deepEqual((await new NativeBlockTrackingService(file).getCheckpoint(1)).pendingRedemptions, [pending]);
  const invalid = { ...checkpoint, pendingRedemptions: [{ ...pending, deposit: { ...pending.deposit, externalChainId: 2 } }] };
  await writeFile(file, JSON.stringify({ "1": invalid }));
  await assert.rejects(new NativeBlockTrackingService(file).getCheckpoint(1), /Invalid native pending redemption/);
  await writeFile(file, JSON.stringify({ "1": { ...checkpoint, pendingRedemptions: [pending, pending] } }));
  await assert.rejects(new NativeBlockTrackingService(file).getCheckpoint(1), /Invalid native pending redemption/);
  for (const chain of ["0", "01", "9007199254740992"]) {
    await writeFile(file, JSON.stringify({ [chain]: 98 }));
    await assert.rejects(new NativeBlockTrackingService(file).getChainIds(), /Invalid native journal chain ID/);
  }
  await writeFile(file, '{broken');
  await assert.rejects(new NativeBlockTrackingService(file).getCheckpoint(1));
});

test("native quarantine reconciliation is immutable and survives stale checkpoint saves", async t => {
  const { NativeBlockTrackingService } = await import("./nativeBlockTrackingService");
  const dir = issueTempDir(issuePath(issueTmpdir(), "native-quarantine-"));
  t.after(() => removeIssueDir(dir, { recursive: true, force: true }));
  const service = new NativeBlockTrackingService(issuePath(dir, "cursor.json"));
  const hash = "0x" + "a".repeat(64);
  const evidence = { ...log(false, 1), blockNumber: "0x64", blockHash: hash };
  const quarantine: import("../types").NativeQuarantinedLog = {
    id: `${"6".repeat(64)}:1`,
    block: 100,
    firstSeenAt: 10,
    reason: "invalid payload",
    log: {
      address: evidence.address, blockHash: hash, blockNumber: evidence.blockNumber,
      transactionHash: evidence.transactionHash, logIndex: evidence.logIndex,
      topics: evidence.topics, data: "0x",
    },
    history: [{ id: "initial", status: "quarantined", at: 10, reason: "invalid payload" }],
  };
  await service.saveCheckpoint(1, { block: 200, reconciliationBlock: 1, quarantinedLogs: [quarantine] });
  assert.equal((await service.getHealth())["1"].quarantineCount, 1);
  assert.equal((await service.listQuarantinedLogs())[0].chainId, 1);
  const stale = await service.getCheckpoint(1);
  await service.reconcileQuarantinedLogById(`1:${quarantine.id}`, " deployment operator ", " reviewed junk ", 20);
  await service.saveCheckpoint(1, stale);
  const persisted = await service.getCheckpoint(1);
  assert.deepEqual(persisted.quarantinedLogs?.[0].history.map(status => status.status),
    ["quarantined", "reconciled"]);
  const reconciliation = persisted.quarantinedLogs?.[0].history[1];
  assert.equal(reconciliation?.status === "reconciled" && reconciliation.actor, "deployment operator");
  assert.equal(reconciliation?.status === "reconciled" && reconciliation.reason, "reviewed junk");
  assert.equal((await service.getHealth())["1"].quarantineCount, 0);
  await assert.rejects(
    service.reconcileQuarantinedLog(1, quarantine.id, "operator", "again", 30),
    /already reconciled/,
  );
});

test("native RPC log agreement detects omitted events, accepts ordering differences, and checks block hashes", async t => {
  const rpc = await import("./rpcService");
  const { fetch } = await import("../utils/api");
  const config = await import("../config");
  t.mock.method(config, "getChainRpcUrls", () => ["https://one.test", "https://two.test"]);
  const entry = { ...log(false), blockNumber: "0x64", blockHash: "0x" + "a".repeat(64), logIndex: "0x0" };
  let omitted = true, mismatch = false, malformed = false;
  t.mock.method(fetch, "post", async (url: string, body: any) => {
    if (body.method === "eth_getBlockByNumber") return { result: { number: "0x64", hash: "0x" + (mismatch && url.includes("two") ? "b" : "a").repeat(64) } };
    if (malformed) return { result: null };
    const rows = [entry, { ...entry, logIndex: "0x1" }];
    return { result: url.includes("two") ? omitted ? [] : rows.reverse() : rows };
  });
  const scan = () => rpc.getVerifiedNativeLogs(1, 99, 100, address("5"), [entry.topics[0]]);
  await assert.rejects(scan(), /log disagreement/);
  omitted = false;
  assert.equal((await scan()).length, 2);
  assert.equal(await rpc.getVerifiedBlockHash(1, 100), entry.blockHash);
  mismatch = true;
  await assert.rejects(rpc.getVerifiedBlockHash(1, 100), /block disagreement/);
  malformed = true;
  await assert.rejects(scan(), /Invalid native scan logs/);
});

test("native sweep recovers old omissions, avoids recorded payouts and detects reorgs", async t => {
  const rpc = await import("./rpcService");
  const cirrus = await import("./cirrusService");
  const bridgeService = await import("./bridgeService");
  const { nativeBlockTrackingService: cursor } = await import("./nativeBlockTrackingService");
  const { pollChainNativeRedemptions } = await import("../polling/nativeRedemptionPolling");
  const { parseNativeDepositLog } = await import("../utils/nativeRedemption");
  process.env.CHAIN_1_NATIVE_REPRESENTATION_BRIDGE_ADDRESS = address("5");
  process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
  t.mock.method(rpc, "isChainConfigured", () => true);
  t.mock.method(rpc, "getVerificationBlockNumber", async () => 5012);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => 5000);
  let state = { block: 5000, hash: "0x" + "a".repeat(64), reconciliationBlock: 0, bridge: address("5") };
  t.mock.method(cursor, "getCheckpoint", async () => state);
  const save = t.mock.method(cursor, "saveCheckpoint", async (_chain, next) => { state = next as typeof state; });
  let hash = state.hash, changing = false, hashReads = 0;
  t.mock.method(rpc, "getVerifiedBlockHash", async () => { hashReads++; return changing && hashReads > 2 ? "0x" + "c".repeat(64) : hash; });
  const ranges: number[][] = [];
  const entry = { ...log(false), blockNumber: "0x64", blockHash: hash };
  t.mock.method(rpc, "getVerifiedNativeLogs", async (_chain, from, to) => {
    ranges.push([from, to]);
    return from <= 100 && to >= 100 ? [{ ...entry, blockHash: hash }] : [];
  });
  let known: any[] = [];
  t.mock.method(cirrus, "getRecordedNativeRedemptions", async () => known);
  const record = t.mock.method(bridgeService, "recordNativeDepositBatch", async () => { known = [parseNativeDepositLog(1, entry)]; });
  await pollChainNativeRedemptions(1);
  assert.ok(ranges.some(([from, to]) => from === 1 && to === 2000), "old history is swept from the deployment block");
  assert.equal(record.mock.callCount(), 1);
  assert.equal(state.reconciliationBlock, 2001);
  state.reconciliationBlock = 0;
  known = [{ ...known[0], minFinalOut: "0".repeat(40) }];
  await pollChainNativeRedemptions(1);
  assert.equal(record.mock.callCount(), 1, "equivalent zero formatting spends no additional transaction fees");
  hash = "0x" + "b".repeat(64);
  ranges.length = 0;
  await pollChainNativeRedemptions(1);
  assert.equal(ranges[0][0], 1, "deep reorg resets discovery to the on-chain cursor");
  assert.equal(state.block, 2000);
  hashReads = 0; changing = true;
  const count = save.mock.callCount();
  await assert.rejects(pollChainNativeRedemptions(1), /reorg|canonical/);
  assert.equal(save.mock.callCount(), count, "unstable chain cannot advance checkpoint");
});

test("native cancellation recovers Safe proposals and records only confirmed, matching cancellation evidence", async t => {
  const rpcService = await import("./rpcService");
  const safeQueue = await import("./safeProposalService");
  const external = await import("./externalWithdrawalService");
  const strato = await import("../utils/stratoHelper");
  const attestations = await import("./settlementAttestationService");
  const { config } = await import("../config");
  const { NATIVE_CANCELLATION_ABI } = await import("../config/bridgeAbi");
  const { verifyNativeMintCancellation } = await import("./nativeVerificationService");
  const { processNativeMintCancellation } = await import("./nativeMintService");
  process.env.CHAIN_11155111_DEPOSIT_CONFIRMATIONS = "12";
  const cancellation = new Interface(NATIVE_CANCELLATION_ABI);
  const source = `0x${config.nativeBridge.address!.replace(/^0x/i, "")}`;
  const w: any = { bridgeStatus: "10", externalChainId: "11155111", externalBridge: address("5"), withdrawalId: "17", requestedAt: "1" };
  const mintId = keccak256(AbiCoder.defaultAbiCoder().encode(["uint256", "address", "uint256"], [2001, source, 17]));
  const hash = `0x${"a".repeat(64)}`;
  let canceled = false, minted = false, role = true, head = 1000000, saved: any, published = 0;
  const calls: any[] = [];
  const event = cancellation.encodeEventLog(cancellation.getEvent("NativeMintCanceled")!, [mintId, 2001, source, 17]);
  let receipt: any = { status: "0x1", blockNumber: "0x1", blockHash: `0x${"b".repeat(64)}`, transactionHash: hash,
    logs: [{ ...event, address: w.externalBridge }] };
  t.mock.method(rpcService, "getChainProvider", () => ({ call: async (tx: any) => {
    const name = cancellation.parseTransaction(tx)!.name;
    return cancellation.encodeFunctionResult(name, [name === "canceledMints" ? canceled : name === "processedMints" ? minted : role]);
  } }) as any);
  t.mock.method(rpcService, "getTransactionReceiptsBatch", async () => new Map([[hash, receipt]]));
  t.mock.method(rpcService, "getVerificationBlockNumber", async () => head);
  t.mock.method(rpcService, "getFinalizedBlockNumber", async () => 1000000);
  t.mock.method(rpcService, "getVerifiedBlockHash", async () => `0x${"b".repeat(64)}`);
  t.mock.method(external, "getEventTransactionHash", async () => hash);
  t.mock.method(strato, "execute", async (call: any) => { calls.push(call); });
  t.mock.method(strato, "executeAsRelayer", async (call: any) => { calls.push(call); });
  let cancellationAttestationError = "";
  const attestCancellation = t.mock.method(
    attestations,
    "attestNativeCancellation",
    async () => {
      if (cancellationAttestationError) {
        throw new Error(cancellationAttestationError);
      }
    },
  );
  let queueRecorded: any;
  t.mock.method(safeQueue, "withSafeProposalQueue", async (_chain: number, _key: string, work: any, recorded: any) => (queueRecorded = recorded, work)({
    apiKit: { getNextNonce: async () => "4", getTransaction: async () => { throw { status: 404 }; },
      proposeTransaction: async (p: any) => { saved = p; published++; } },
    protocolKit: { getNonce: async () => 4, createTransaction: async ({ transactions, options }: any) => ({ data: { ...transactions[0], nonce: options.nonce } }),
      getTransactionHash: async () => hash, signHash: async () => ({ data: "signature" }) },
  }, saved));
  await verifyNativeMintCancellation(w, 2001n, source, hash);
  await assert.rejects(processNativeMintCancellation({ ...w, bridgeStatus: "2" }, "2001"), /not requested/);
  role = false;
  await assert.rejects(processNativeMintCancellation(w, "2001"), /configured Safe/);
  role = true;
  await processNativeMintCancellation(w, "2001");
  assert.equal(calls.pop().method, "recordWithdrawalCancellationProposal");
  const original = saved;
  await processNativeMintCancellation(w, "2001");
  assert.equal(saved, original, "restart republishes the same durable proposal");
  assert.equal(published, 2);
  await processNativeMintCancellation({ ...w, cancellationProposalHash: hash }, "2001");
  assert.equal(queueRecorded.hash, hash, "the cancellation proposal recorded on STRATO is offered for reuse after journal loss");
  assert.equal(queueRecorded.accepts(saved.safeTransactionData), true);
  assert.equal(queueRecorded.accepts({ ...saved.safeTransactionData, data: "0x" }), false);
  calls.length = 0; minted = true;
  await assert.rejects(processNativeMintCancellation(w, "2001"), /already executed/);
  assert.equal(calls.length, 0);
  minted = false; canceled = true; head = 1;
  await assert.rejects(processNativeMintCancellation(w, "2001"), /awaiting finalized confirmation/);
  head = 1000000; receipt.__rpcDisagreement = true;
  await assert.rejects(processNativeMintCancellation(w, "2001"), /disagreement/);
  delete receipt.__rpcDisagreement;
  receipt.logs[0].address = address("6");
  await assert.rejects(processNativeMintCancellation(w, "2001"), /evidence mismatch/);
  assert.equal(calls.length, 0);
  receipt.logs[0].address = w.externalBridge;
  await processNativeMintCancellation(w, "2001");
  assert.equal(calls.pop().method, "recordWithdrawalCancellationEvidence");
  cancellationAttestationError = "native cancellation quorum unavailable";
  await assert.rejects(
    processNativeMintCancellation({ ...w, cancellationTxHash: hash }, "2001"),
    /native cancellation quorum unavailable/,
  );
  assert.equal(calls.length, 0, "escrow cannot unlock before verifier quorum");
  cancellationAttestationError = "";
  await processNativeMintCancellation({ ...w, cancellationTxHash: hash }, "2001");
  assert.equal(calls.pop().method, "refundCanceledWithdrawal");
  assert.equal(attestCancellation.mock.callCount(), 2);
  assert.equal(calls.length, 0, "indexed evidence is not recorded twice");
});

test("native cancellation recovery finalizes a verified winning mint instead of proposing a refund", async t => {
  const mint = await import("./nativeMintService");
  const verification = await import("./nativeVerificationService");
  const attestations = await import("./settlementAttestationService");
  const strato = await import("../utils/stratoHelper");
  const api = await import("../utils/api");
  const { recoverNativeWithdrawalCancellation } = await import("./bridgeService");
  t.mock.method(api.eth, "get", async () => ({ networkID: "2001" }));
  t.mock.method(mint, "buildNativeMintRequest", async () => ({} as any));
  let hash: string | null = "mint-hash";
  t.mock.method(mint, "getExistingNativeMintTxHash", async () => hash);
  let verified = false;
  t.mock.method(verification, "verifyNativeMint", async () => { if (!verified) throw new Error("awaiting confirmations"); });
  t.mock.method(attestations, "attestNativeWithdrawal", async () => undefined);
  const calls: any[] = [];
  t.mock.method(strato, "executeAsRelayer", async call => { calls.push(call); });
  const cancel = t.mock.method(mint, "processNativeMintCancellation", async () => {});
  const w: any = { withdrawalId: "917", bridgeStatus: "10", externalBridge: address("5") };
  await assert.rejects(recoverNativeWithdrawalCancellation(w), /awaiting confirmations/);
  assert.equal(calls.length, 0);
  assert.equal(cancel.mock.callCount(), 0);
  verified = true;
  await recoverNativeWithdrawalCancellation(w);
  assert.equal(calls[0].method, "finalizeWithdrawal");
  assert.equal(cancel.mock.callCount(), 0);
  hash = null;
  await recoverNativeWithdrawalCancellation(w);
  assert.equal(cancel.mock.callCount(), 1);
});
