import assert from "node:assert/strict";
import test from "node:test";
import { eth, strato } from "../../utils/appApiHelper";
import * as txBuilder from "../../utils/txBuilder";
import * as config from "../../config/config";
import { claimAirdrop, getAirdrop } from "./airdrop.service";

const CLAIM = "e88eb165277489bebb5766ca27b00a93642cb80b";
const CLAIMER = "1b7dc206ef2fe3aab27404b88c36470ccf16c0ce";
const DEADLINE = 1795553087;

const withContract = (t: any, address: string) => {
  const previous = config.airdropClaimAddress;
  (config as any).airdropClaimAddress = address;
  t.after(() => {
    (config as any).airdropClaimAddress = previous;
  });
};

// The node's storage API as helium answers it: one row for a written key, none otherwise.
const mockStorage = (t: any, values: Record<string, string>): string[] => {
  const keys: string[] = [];
  t.mock.method(eth, "get", async (_token: string, path: string, request?: any) => {
    assert.equal(path, "/storage");
    assert.equal(request.params.address, CLAIM);
    const key: string = request.params.key;
    keys.push(key);
    return { status: 200, data: key in values ? [{ address: CLAIM, key, value: values[key] }] : [] };
  });
  return keys;
};

// The tests run in order: the service keeps the deadline once it has read a sealed one.

test("no contract configured: claims are not open and the node is not asked", async (t) => {
  withContract(t, "");
  const keys = mockStorage(t, {});
  assert.deepEqual(await getAirdrop("token", CLAIMER), { deadline: 0, account: null, allocation: "0", claimed: false });
  assert.deepEqual(keys, []);
});

test("before the seal only the deadline is read and no allocation is reported", async (t) => {
  withContract(t, CLAIM);
  const keys = mockStorage(t, { [`allocation[${CLAIMER}]`]: "100000000000000" });
  assert.deepEqual(await getAirdrop("token", CLAIMER), { deadline: 0, account: null, allocation: "0", claimed: false });
  assert.deepEqual(keys, ["deadline"]);
});

test("a storage answer that is not a list fails instead of reading as no allocation", async (t) => {
  withContract(t, CLAIM);
  t.mock.method(eth, "get", async () => ({ status: 200, data: { error: "unavailable" } }));
  await assert.rejects(getAirdrop("token", CLAIMER), /storage read of deadline failed/);
});

test("after the seal the account's allocation and claimed flag are read by lowercase 40-hex keys", async (t) => {
  withContract(t, CLAIM);
  const keys = mockStorage(t, {
    deadline: String(DEADLINE),
    [`allocation[${CLAIMER}]`]: "100000000000000",
    [`claimed[${CLAIMER}]`]: "true",
  });
  assert.deepEqual(await getAirdrop("token", `0x${CLAIMER.toUpperCase()}`), {
    deadline: DEADLINE,
    account: CLAIMER,
    allocation: "100000000000000",
    claimed: true,
  });
  assert.deepEqual(keys.sort(), [`allocation[${CLAIMER}]`, `claimed[${CLAIMER}]`, "deadline"]);
});

test("the sealed deadline is not read again, and unwritten slots read as no allocation", async (t) => {
  withContract(t, CLAIM);
  const other = "00000000000000000000000000000000000000aa";
  const keys = mockStorage(t, {});
  assert.deepEqual(await getAirdrop("token", other), { deadline: DEADLINE, account: other, allocation: "0", claimed: false });
  assert.deepEqual(keys.sort(), [`allocation[${other}]`, `claimed[${other}]`]);
});

test("without a valid address only the deadline is reported", async (t) => {
  withContract(t, CLAIM);
  const keys = mockStorage(t, {});
  const guest = { deadline: DEADLINE, account: null, allocation: "0", claimed: false };
  assert.deepEqual(await getAirdrop("token"), guest);
  assert.deepEqual(await getAirdrop("token", "abc]"), guest);
  assert.deepEqual(keys, []);
});

test("claimAirdrop sends claim() from the caller to the configured contract", async (t) => {
  withContract(t, CLAIM);
  t.mock.method(txBuilder, "buildFunctionTx", async (inputs: any, userAddress: string) => {
    assert.deepEqual(inputs, { contractName: "SnapshotClaim", contractAddress: CLAIM, method: "claim", args: {} });
    assert.equal(userAddress, CLAIMER);
    return { txs: [], txParams: {} } as any;
  });
  t.mock.method(strato, "post", async () => ({ status: 200, data: [{ status: "Success", hash: "ab" }] }));
  const result = await claimAirdrop("token", CLAIMER);
  assert.equal(result.status, "Success");
});
