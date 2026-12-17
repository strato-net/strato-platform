import assert from "node:assert/strict";
import test from "node:test";

for (const name of [
  "BA_USERNAME", "BA_PASSWORD", "CLIENT_SECRET", "CLIENT_ID", "OPENID_DISCOVERY_URL",
  "RELAYER_BA_USERNAME", "RELAYER_BA_PASSWORD", "RELAYER_CLIENT_SECRET", "RELAYER_CLIENT_ID",
  "RELAYER_OPENID_DISCOVERY_URL", "EXTERNAL_ASSET_BRIDGE_ADDRESS", "PRICE_ORACLE_ADDRESS",
  "SAFE_ADDRESS", "SAFE_PROPOSER_ADDRESS", "SAFE_PROPOSER_KMS_KEY_ID", "SAFE_PROPOSER_KMS_REGION",
]) process.env[name] ||= "1".repeat(40);
process.env.SENDGRID_API_KEY ||= "SG.test.test";
process.env.STRATO_TOKEN_ADDRESS ||= "3".repeat(40);

const word = (value: bigint) => value.toString(16).padStart(64, "0");
const result = (...values: bigint[]) => ({ result: `0x${values.map(word).join("")}` });
const operator = "a".repeat(40);
const relayer = "b".repeat(40);

const fixture = async (t: any, addresses = { operator, relayer }) => {
  const api = await import("./api");
  const auth = await import("../auth");
  const logger = await import("./logger");
  const processing = await import("../services/processingIssueService");
  const { config } = await import("../config");
  const records: Array<{ context: any; error: any }> = [];
  const resolutions: any[] = [];

  config.strato.tokenAddress = "3".repeat(40);
  t.mock.method(auth, "getBAUserAddress", async () => addresses.operator);
  t.mock.method(api.relayerStrato, "get", async () => ({ address: addresses.relayer }));
  t.mock.method(logger, "logError", () => {});
  t.mock.method(processing.processingIssueService, "record", async (context, error) => {
    records.push({ context, error });
    return error.issues;
  });
  t.mock.method(processing.processingIssueService, "resolve", async context => {
    resolutions.push(context);
  });

  return { api, config, processing, records, resolutions };
};

const mockActiveFeeRouter = (t: any, api: any, balance?: (to: string) => bigint) =>
  t.mock.method(api.fetch, "post", async (_url: string, body: any) => {
    if (body.method === "eth_blockNumber") return { result: "0x64" };
    const data = body.params[0].data;
    if (data === "0x56557016") return result(0x1234n);
    if (data === "0x80faa3d2") return result(0n);
    if (data === "0x462d073f") return result(2n * 10n ** 16n, 1n, 1n);
    if (data.startsWith("0x70a08231") && balance) return result(balance(body.params[0].to));
    throw new Error(`Unexpected RPC call ${body.method} ${data}`);
  });

test("checks operator and relayer with FeeRouter-aware capacity without exiting", async t => {
  const f = await fixture(t);
  const exit = t.mock.method(process, "exit", (() => {
    throw new Error("balance checker must not terminate the service");
  }) as any);
  mockActiveFeeRouter(t, f.api);
  const balances = new Map([
    [`${f.config.strato.tokenAddress}:${operator}`, 10n * 10n ** 18n],
    [`${f.config.usdst.address}:${relayer}`, 1n * 10n ** 18n],
  ]);
  t.mock.method(f.api.cirrus, "get", async (_path: string, request: any) => [{
    balance: String(balances.get(`${request.params.address.slice(3)}:${request.params.key.slice(3)}`) || 0n),
  }]);

  const { checkBalances } = await import("./balanceCheck");
  await checkBalances();

  assert.equal(f.records.length, 1);
  assert.equal(f.records[0].context.account, relayer);
  assert.equal(f.records[0].error.issues[0].code, "FUNDING_REQUIRED");
  assert.equal(f.records[0].error.issues[0].details.available, "50");
  assert.ok(f.resolutions.some(context => context.account === operator));
  assert.equal(exit.mock.callCount(), 0);
});

test("falls back to on-chain balanceOf when Cirrus returns no row", async t => {
  const f = await fixture(t, { operator, relayer: operator });
  let fallbackCalls = 0;
  mockActiveFeeRouter(t, f.api, to => {
    fallbackCalls += 1;
    return to.replace(/^0x/, "") === f.config.strato.tokenAddress ? 10n * 10n ** 18n : 0n;
  });
  t.mock.method(f.api.cirrus, "get", async () => []);

  const { checkBalances } = await import("./balanceCheck");
  await checkBalances();

  assert.equal(fallbackCalls, 3);
  assert.equal(f.records.length, 0);
  assert.ok(f.resolutions.some(context => context.account === operator));
});

test("reports missing STRATO_TOKEN_ADDRESS as configuration, not funding", async t => {
  const f = await fixture(t);
  f.config.strato.tokenAddress = undefined;
  mockActiveFeeRouter(t, f.api);
  const balanceReads = t.mock.method(f.api.cirrus, "get", async () => {
    throw new Error("balance reads must not run without STRATO_TOKEN_ADDRESS");
  });

  const { checkBalances } = await import("./balanceCheck");
  await checkBalances();

  assert.equal(balanceReads.mock.callCount(), 0);
  assert.equal(f.records.length, 1);
  assert.equal(f.records[0].error.issues[0].code, "CONFIGURATION");
  assert.equal(f.records[0].context.stage, "fee-configuration");
});
