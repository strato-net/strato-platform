import assert from "node:assert/strict";
import test from "node:test";
import { mkdir, mkdtemp, rm, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { Interface, Wallet, keccak256, toUtf8Bytes } from "ethers";

for (const name of ["BA_USERNAME", "BA_PASSWORD", "CLIENT_SECRET", "CLIENT_ID", "OPENID_DISCOVERY_URL", "EXTERNAL_ASSET_BRIDGE_ADDRESS", "STRATO_NATIVE_BRIDGE_ADDRESS",
  "PRICE_ORACLE_ADDRESS", "SAFE_ADDRESS", "SAFE_PROPOSER_ADDRESS", "SENDGRID_API_KEY", "STRATO_NODE_URL", "RELAYER_BA_USERNAME", "RELAYER_BA_PASSWORD",
  "RELAYER_CLIENT_SECRET", "RELAYER_CLIENT_ID", "RELAYER_OPENID_DISCOVERY_URL", "SAFE_PROPOSER_KMS_KEY_ID", "SAFE_PROPOSER_KMS_REGION"])
  process.env[name] ||= "1".repeat(40);
process.env.SENDGRID_API_KEY = "SG.test.test";
process.env.CHAIN_1_DEPOSIT_CONFIRMATIONS = "12";
process.env.EXTERNAL_BRIDGE_MANUAL_REVIEW_VALIDITY_SECONDS = "604800";
const addr = (n: string) => `0x${n.repeat(40)}`;
const hash = `0x${"a".repeat(64)}`, blockHash = `0x${"b".repeat(64)}`;

test("EAB restart recovers the external refund and waits for verifier proof before finalizing", async t => {
  const rpc = await import("./rpcService"), cirrus = await import("./cirrusService"), event = await import("./depositEventService");
  const bridge = await import("./bridgeService"), attestation = await import("./settlementAttestationService"), strato = await import("../utils/stratoHelper");
  const { DEPOSIT_REFUND_ABI } = await import("../config/bridgeAbi");
  const { recoverExternalDepositRefund } = await import("./depositRefundService");
  const iface = new Interface(DEPOSIT_REFUND_ABI);
  const record = { externalTxHash: blockHash, externalToken: addr("3"), externalSender: addr("4"), externalTokenAmount: "100" };
  t.mock.method(cirrus, "getRecordedDepositReviews", async () => [record] as any);
  t.mock.method(cirrus, "getDepositRefundVault", async () => addr("2"));
  t.mock.method(event, "recoverDepositObservation", () => ({ ...record, externalChainId: 1, depositRouter: addr("5"), depositId: "7", targetStratoToken: addr("6") }) as any);
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[blockHash, { blockNumber: "0x64" }]]) as any);
  t.mock.method(bridge, "getStratoNetworkId", async () => 90071992547409939999n);
  let logs = [{ transactionHash: hash }];
  const scanned: number[] = [];
  const provider = { getBlock: async (tag: any) => tag === "latest" ? { timestamp: 1000, number: 112 } : { timestamp: tag * 8, number: tag },
    getLogs: async ({ fromBlock }: any) => { scanned.push(fromBlock); return logs; },
    call: async ({ data }: any) => {
      const name = iface.parseTransaction({ data })!.name;
      const values: Record<string, any> = { signerSetVersion: 1, maxAuthorizationValiditySeconds: 1800, depositRefundId: blockHash, refundedDeposits: true };
      return iface.encodeFunctionResult(name, [values[name]]);
    } };
  t.mock.method(rpc, "getChainProvider", () => provider as any);
  let confirmed = false;
  t.mock.method(attestation, "requestVerifierQuorum", async (_chain, route, payload: any) => {
    assert.equal(route, "/v1/attest-deposit-refund"); assert.equal(payload.refundTxHash, hash);
    assert.equal(payload.authorization.recipient, record.externalSender);
    if (!confirmed) throw new Error("confirmations pending");
    return {} as any;
  });
  const execute = t.mock.method(strato, "execute", async (call: any) => {
    assert.equal(call.method, "finalizeDepositRefund"); assert.equal(call.args.refundTxHash, hash); return "finalized";
  });
  await assert.rejects(recoverExternalDepositRefund(1, addr("5"), "7"), /confirmations pending/);
  assert.equal(execute.mock.callCount(), 0);
  confirmed = true;
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(execute.mock.callCount(), 1);
  logs = [];
  await assert.rejects(recoverExternalDepositRefund(1, addr("5"), "7"), /event not found/);
  assert.equal(execute.mock.callCount(), 1, "a replay flag alone is not refund evidence");
  assert.equal(Math.min(...scanned), 100, "the refund event is searched from the deposit block, not from genesis");
});

test("EAB deposit refunds reuse and replace persisted Safe approval proposals", async t => {
  const rpc = await import("./rpcService"), cirrus = await import("./cirrusService"), event = await import("./depositEventService");
  const bridge = await import("./bridgeService"), helper = await import("../utils/safeHelper"), strato = await import("../utils/stratoHelper");
  const { DEPOSIT_REFUND_ABI } = await import("../config/bridgeAbi");
  const { recoverExternalDepositRefund } = await import("./depositRefundService");
  const directory = await mkdtemp(path.join(tmpdir(), "external-refund-test-")), cwd = process.cwd();
  process.chdir(directory); t.after(async () => { process.chdir(cwd); await rm(directory, { recursive: true, force: true }); });
  const iface = new Interface(DEPOSIT_REFUND_ABI);
  const record = { externalTxHash: blockHash, externalToken: addr("3"), externalSender: addr("4"), externalTokenAmount: "100" };
  t.mock.method(cirrus, "getRecordedDepositReviews", async () => [record] as any);
  t.mock.method(cirrus, "getDepositRefundVault", async () => addr("2"));
  let recorded: string | undefined, records = 0;
  t.mock.method(cirrus, "getDepositRefundProposal", async () => recorded);
  t.mock.method(strato, "execute", async ({ method, args }: any) => {
    assert.equal(method, "recordDepositRefundProposal");
    records++;
    recorded = args.proposalHash;
    return "recorded";
  });
  t.mock.method(event, "recoverDepositObservation", () => ({ ...record, externalChainId: 1, depositRouter: addr("5"), depositId: "7", targetStratoToken: addr("6") }) as any);
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[blockHash, { blockNumber: "0x64" }]]) as any);
  t.mock.method(bridge, "getStratoNetworkId", async () => 90071992547409939999n);
  const validity = 604800;
  let timestamp = 1000, currentNonce = 0;
  const provider = { getBlock: async () => ({ timestamp, number: 112 }),
    call: async ({ data }: any) => {
      const name = iface.parseTransaction({ data })!.name;
      const values: Record<string, any> = {
        signerSetVersion: 1, maxAuthorizationValiditySeconds: validity, depositRefundId: blockHash,
        refundedDeposits: false, depositRefundReviewDigest: hash, depositRefundApprovalDeadline: 0,
      };
      return iface.encodeFunctionResult(name, [values[name]]);
    } };
  t.mock.method(rpc, "getChainProvider", () => provider as any);
  const published = new Map<string, any>(); let proposals = 0;
  t.mock.method(helper, "initializeSafeForChain", async () => ({
    apiKit: {
      getNextNonce: async () => currentNonce,
      getTransaction: async (safeHash: string) => {
        if (!published.has(safeHash)) throw Object.assign(new Error("Not found"), { status: 404 });
        return published.get(safeHash);
      },
      proposeTransaction: async ({ safeAddress, safeTxHash, safeTransactionData }: any) => {
        proposals++; published.set(safeTxHash, { ...safeTransactionData, safe: safeAddress, nonce: String(safeTransactionData.nonce), isExecuted: false });
      },
    },
    protocolKit: {
      getNonce: async () => currentNonce,
      createTransaction: async ({ transactions, options }: any) => ({ data: { ...transactions[0], nonce: options.nonce } }),
      getTransactionHash: async ({ data }: any) => keccak256(toUtf8Bytes([data.to, data.data, data.nonce].join())),
      signHash: async () => ({ data: "safe-signature" }),
    },
  }) as any);
  await recoverExternalDepositRefund(1, addr("5"), "7");
  timestamp++;
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 1, "an unexpired pending approval is reused when equal validity windows move forward");
  assert.equal(records, 1, "the reused approval hash is recorded on STRATO only once");
  timestamp = 1_000_000;
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 2, "proposal is replaced when it cannot cover a fresh verifier authorization");
  currentNonce = 1;
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 3, "a consumed nonce produces a fresh proposal instead of blocking forever");
  const proposalDirectories = await import("node:fs/promises").then(fs => fs.readdir(path.join(directory, "data", "safe-proposals")));
  const files = await import("node:fs/promises").then(fs => fs.readdir(path.join(directory, "data", "safe-proposals", proposalDirectories[0])));
  assert.equal(files.length, 1);
  const journals = path.join(directory, "data", "safe-proposals");
  await rm(journals, { recursive: true });
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 3, "after journal loss the pending proposal recorded on STRATO is reused");
  await rm(journals, { recursive: true, force: true });
  published.get(recorded!).data = "0x";
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 4, "a Safe service answer that does not hash to the recorded proposal is not adopted");
  await rm(journals, { recursive: true });
  published.get(recorded!).isExecuted = true;
  await recoverExternalDepositRefund(1, addr("5"), "7");
  assert.equal(proposals, 5, "an executed recorded proposal is not adopted");
});

test("native Safe refunds survive restart, deduplicate proposals, replace stale nonces and verify completion", async t => {
  const rpc = await import("./rpcService"), cirrus = await import("./cirrusService"), bridgeService = await import("./bridgeService");
  const native = await import("./nativeVerificationService"), configModule = await import("../config");
  const attestations = await import("./settlementAttestationService");
  const helper = await import("../utils/safeHelper"), strato = await import("../utils/stratoHelper");
  const axios = await import("axios");
  const { NATIVE_REFUND_ABI } = await import("../config/bridgeAbi");
  const { recoverNativeDepositRefund } = await import("./depositRefundService");
  const directory = await mkdtemp(path.join(tmpdir(), "native-refund-test-")), cwd = process.cwd();
  process.chdir(directory); t.after(async () => { process.chdir(cwd); await rm(directory, { recursive: true, force: true }); });
  const wallets = [Wallet.createRandom(), Wallet.createRandom()];
  t.mock.method(configModule, "getNativeVerifierUrls", () => ["https://native-verifier-1.test", "https://native-verifier-2.test"]);
  const kms = await import("../utils/kmsSigner"), { verifySignedVerifierAccess } = await import("../signer/accessControl");
  const runtimeAccess = Wallet.createRandom();
  Object.assign(process.env, { RUNTIME_ACCESS_ADDRESS: runtimeAccess.address, RUNTIME_ACCESS_KMS_KEY_ID: "runtime-access-key", RUNTIME_ACCESS_KMS_REGION: "us-east-1" });
  t.mock.method(kms, "signTypedDataWithKms", async (_config: unknown, domain: any, types: any, value: any) => runtimeAccess.signTypedData(domain, types, value));
  t.mock.method(configModule, "getNativeMintExecutorKmsConfig", () => undefined);
  t.mock.method(axios.default, "post", async (url: string, body: any, options: any) => {
    const verifierUrl = new URL(url).origin;
    assert.ok(verifySignedVerifierAccess(options.headers.Authorization, { runtimeAccessAddress: runtimeAccess.address, verifierUrl, chainId: 1n }, Date.now()));
    const wallet = wallets[url.includes("-1.") ? 0 : 1];
    return ({
    data: {
      attestationSigner: wallet.address,
      signature: await wallet.signTypedData(
        {
          name: "StratoNativeRepresentationBridge",
          version: "1",
          chainId: 1,
          verifyingContract: addr("2"),
        },
        {
          RedemptionRefund: [
            { name: "sourceChainId", type: "uint256" },
            { name: "sourceBridge", type: "address" },
            { name: "destinationChainId", type: "uint256" },
            { name: "destinationBridge", type: "address" },
            { name: "redemptionId", type: "uint256" },
            { name: "representationToken", type: "address" },
            { name: "recipient", type: "address" },
            { name: "amount", type: "uint256" },
            { name: "deadline", type: "uint256" },
            { name: "signerSetVersion", type: "uint256" },
          ],
        },
        body.refund,
      ),
    },
  }) as any;
  });
  t.mock.method(bridgeService, "getStratoNetworkId", async () => 90071992547409939999n);
  let originalVerified = true;
  const d: any = { depositId: "d".repeat(64), bridgeStatus: "7", externalChainId: "1", externalBridge: addr("2"),
    externalRedemptionId: "7", representationToken: addr("3"), externalSender: addr("4"), stratoTokenAmount: "100", externalTxHash: blockHash, requestedAt: "2000" };
  t.mock.method(native, "verifyNativeRedemptionsBatch", async () => new Map([[d.depositId, originalVerified]]));
  const iface = new Interface(NATIVE_REFUND_ABI);
  const validity = 604800n;
  let refunded = false, timestamp = 1000, signerSetVersion = 3, head = 111, currentNonce = 0, approvedUntil = 0n, recorded: string | undefined;
  const scanned: number[] = [];
  const provider = { getBlock: async (tag: any) => tag === "latest" ? { timestamp, number: 112 } : { timestamp: tag * 8, number: tag },
    getLogs: async ({ fromBlock }: any) => { scanned.push(fromBlock); return [{ transactionHash: hash }]; },
    call: async ({ data }: any) => {
      const parsed = iface.parseTransaction({ data })!;
      const value = parsed.name === "hasRole" ? parsed.args[1].toLowerCase() === addr("1")
        : parsed.name === "refundedRedemptions" ? refunded
          : parsed.name === "redemptionRefundReviewDigest" ? hash
            : parsed.name === "redemptionRefundApprovalDeadline" ? approvedUntil
          : parsed.name === "attestationSigners" ? wallets.some((wallet) => parsed.args[0] === wallet.address)
            : parsed.name === "attestationThreshold" ? 2
              : parsed.name === "signerSetVersion" ? signerSetVersion : validity;
      return iface.encodeFunctionResult(parsed.name, [value]);
    } };
  t.mock.method(rpc, "getChainProvider", () => provider as any);
  const published = new Map<string, any>(); let proposals = 0, proposedApprovalDeadline: bigint | undefined, submittedRefundDeadline: bigint | undefined;
  t.mock.method(helper, "initializeSafeForChain", async () => ({
    apiKit: { getNextNonce: async () => currentNonce, getTransaction: async (id: string) => {
      if (!published.has(id)) throw Object.assign(new Error("Not found"), { status: 404 }); return published.get(id);
    }, proposeTransaction: async ({ safeAddress, safeTxHash, safeTransactionData }: any) => {
      proposals++; published.set(safeTxHash, { ...safeTransactionData, safe: safeAddress, nonce: String(safeTransactionData.nonce), isExecuted: false });
      const parsed = iface.parseTransaction({ data: safeTransactionData.data })!;
      if (parsed.name === "approveRedemptionRefund") proposedApprovalDeadline = BigInt(parsed.args[1]);
      if (parsed.name === "refundRedemption") submittedRefundDeadline = BigInt(parsed.args[0].deadline);
    } },
    protocolKit: { getNonce: async () => currentNonce,
      createTransaction: async ({ transactions, options }: any) => ({ data: { ...transactions[0], nonce: options.nonce } }),
      getTransactionHash: async ({ data }: any) => keccak256(toUtf8Bytes([data.to, data.data, data.nonce].join())),
      signHash: async () => ({ data: "safe-signature" }) },
  }) as any);
  t.mock.method(cirrus, "getNativeDepositRefundProposal", async () => recorded);
  let evidenceRecords = 0, records = 0, evidence: string | undefined;
  t.mock.method(cirrus, "getNativeDepositRefundEvidence", async () => evidence);
  let finalized = 0;
  t.mock.method(attestations, "attestNativeRefund", async () => undefined);
  t.mock.method(strato, "execute", async ({ method, args }: any) => {
    if (method === "recordDepositRefundProposal") { records++; recorded = args.proposalHash; }
    else if (method === "recordDepositRefundEvidence") { assert.equal(args.refundTxHash, hash); evidence = args.refundTxHash; evidenceRecords++; }
    return "done";
  });
  t.mock.method(strato, "executeAsRelayer", async ({ method }: any) => {
    assert.equal(method, "finalizeDepositRefund");
    finalized++;
    return "done";
  });
  const refundEvent = { address: d.externalBridge, ...iface.encodeEventLog(iface.getEvent("RedemptionRefunded")!, [7, d.representationToken, d.externalSender, 100]) };
  let receipt: any = { transactionHash: hash, blockHash, status: "0x1", blockNumber: "0x64", logs: [refundEvent] };
  t.mock.method(rpc, "getTransactionReceiptsBatch", async () => new Map([[hash, receipt], [blockHash, { blockNumber: "0x64" }]]));
  t.mock.method(rpc, "getVerificationBlockNumber", async () => head);
  t.mock.method(rpc, "getFinalizedBlockNumber", async () => head);
  t.mock.method(rpc, "getVerifiedBlockHash", async () => blockHash);
  originalVerified = false;
  await assert.rejects(recoverNativeDepositRefund(d), /original burn/); assert.equal(proposals, 0);
  originalVerified = true;
  await recoverNativeDepositRefund(d);
  timestamp++;
  await recoverNativeDepositRefund(d);
  assert.equal(proposals, 1); assert.equal(records, 1); assert.equal(evidenceRecords, 0);
  assert.equal(proposedApprovalDeadline, 605800n);
  approvedUntil = proposedApprovalDeadline!;
  timestamp++;
  currentNonce = 1;
  await recoverNativeDepositRefund(d);
  await recoverNativeDepositRefund(d);
  assert.equal(proposals, 2, "Safe approval is followed by one deduplicated refund proposal");
  assert.equal(submittedRefundDeadline, approvedUntil, "fresh authorization is capped at the existing approval");
  signerSetVersion = 4;
  await recoverNativeDepositRefund(d);
  await recoverNativeDepositRefund(d);
  assert.equal(proposals, 3, "signer rotation replaces the queued proposal at the same nonce before expiry");
  currentNonce = 2;
  await recoverNativeDepositRefund(d); assert.equal(proposals, 4);
  timestamp = 3000;
  signerSetVersion = 5;
  await recoverNativeDepositRefund(d);
  await recoverNativeDepositRefund(d);
  assert.equal(proposals, 5, "rotation after expiry renews once and reuses the unconsumed nonce");
  const journal = path.join(directory, "data/native-refunds", `1-${d.externalBridge}-7.json`);
  const saved = await readFile(journal, "utf8"), tampered = JSON.parse(saved);
  // A longer approval lets a rebuilt authorization take a new deadline, so only reuse keeps the proposal count.
  approvedUntil = 10n ** 9n; timestamp++;
  await rm(path.join(directory, "data"), { recursive: true });
  await recoverNativeDepositRefund(d);
  assert.equal(proposals, 5, "after journal loss the pending refund proposal recorded on STRATO is reused");
  await mkdir(path.dirname(journal), { recursive: true });
  tampered.data.value = "1"; await writeFile(journal, JSON.stringify(tampered));
  await assert.rejects(recoverNativeDepositRefund(d), /Invalid native refund proposal journal/);
  await writeFile(journal, saved);
  refunded = true;
  await assert.rejects(recoverNativeDepositRefund(d), (e: any) => e.issues?.[0]?.code === "CONFIRMATIONS_PENDING" && e.issues[0].details.observedConfirmations === String(head - 100));
  receipt.__rpcDisagreement = true;
  await assert.rejects(recoverNativeDepositRefund(d), (e: any) => e.issues?.[0]?.code === "DEPENDENCY_UNAVAILABLE");
  delete receipt.__rpcDisagreement;
  assert.equal(evidenceRecords, 0);
  head = 112; receipt = { ...receipt, logs: [] };
  await assert.rejects(recoverNativeDepositRefund(d), /does not match/);
  receipt = { ...receipt, logs: [refundEvent] };
  await recoverNativeDepositRefund(d);
  assert.equal(evidenceRecords, 1); assert.equal(proposals, 5);
  assert.equal(Math.min(...scanned), 100, "the refund event is searched from the burn's block, not from genesis or the STRATO request time");
  await recoverNativeDepositRefund(d);
  assert.equal(evidenceRecords, 1, "retries do not re-record evidence");
  assert.equal(finalized, 2);
});
