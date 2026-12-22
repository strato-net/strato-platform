// End-to-end check of the API and the commit step against a real Postgres.
// Needs postgres_host/postgres_password etc. in the environment; without a
// postgres_host it reports itself skipped so `npm test` still runs anywhere.
if (!process.env.postgres_host) {
  console.log("db.test: SKIPPED (set postgres_host/postgres_password to run the Postgres suite)");
  process.exit(0);
}
const [keyA, keyB, keyInternal] = ["a", "b", "i"].map((c) => c.repeat(32));
process.env.PARTNER_REFERRALS_DB_NAME = "partner_referrals_test";
process.env.PARTNER_API_KEYS = `creatorwire:${keyA},other:${keyB}`;
process.env.PARTNER_INTERNAL_KEY = keyInternal;
process.env.PARTNER_REF_LINK_BASE = "https://app.example/";
import assert from "assert";
import crypto from "crypto";
import express from "express";
import { AddressInfo } from "net";
import { bootstrapDb } from "../src/db/bootstrap";
import { pool, query } from "../src/db/pool";
import { router } from "../src/api/routes";
import { commit, pollFromStoredPosition, Position, prune } from "../src/indexer/cirrus";
import { State } from "../src/indexer/activity";
import { config } from "../src/config";

const alice = "11".repeat(20);
const bob = "22".repeat(20);
const owner = "33".repeat(20);
const carol = "44".repeat(20);

(async () => {
  await bootstrapDb();
  await query("TRUNCATE activity, referrals, codes, prices, pools, progress CASCADE");
  const server = express().use(router).listen(0);
  const base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/partner-api`;
  const call = async (method: string, path: string, key?: string, body?: object) => {
    const res = await fetch(base + path, {
      method,
      headers: { ...(key ? { Authorization: `Bearer ${key}` } : {}), "Content-Type": "application/json" },
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, body: (await res.json()) as any };
  };

  // --- Endpoint 1: issue a code ---
  assert.strictEqual((await call("POST", "/referrals/codes", undefined, { external_user_id: "u1" })).status, 401);
  const bad = await call("POST", "/referrals/codes", "nope", { external_user_id: "u1" });
  assert.deepStrictEqual([bad.status, bad.body.error.code], [401, "UNAUTHORIZED"]);
  assert.strictEqual((await call("POST", "/referrals/codes", "x".repeat(32), { external_user_id: "u1" })).status, 401);
  const missing = await call("POST", "/referrals/codes", keyA, { email: "a@example.com" });
  assert.deepStrictEqual([missing.status, missing.body.error.code], [400, "BAD_REQUEST"]);
  assert.strictEqual((await call("POST", "/referrals/codes", keyA, { external_user_id: "u1", wallet: "0x12" })).status, 400);
  assert.strictEqual((await call("POST", "/referrals/codes", keyA, { external_user_id: "u\0" })).status, 400);
  assert.strictEqual((await call("POST", "/referrals/codes", keyA, { external_user_id: "u".repeat(200_000) })).status, 400, "oversized body");

  const first = await call("POST", "/referrals/codes", keyA, { external_user_id: "u1", email: "Owner@Example.com" });
  assert.strictEqual(first.status, 200);
  assert.match(first.body.code, /^[A-Z2-9]{10}$/);
  assert.deepStrictEqual(first.body, { code: first.body.code, ref_link: `https://app.example/?ref=${first.body.code}`, created: true });
  const code = first.body.code;
  // Same user again: same code, and the wallet shared this time is taken in
  const again = await call("POST", "/referrals/codes", keyA, { external_user_id: "u1", wallet: `0x${owner}` });
  assert.deepStrictEqual([again.body.code, again.body.created], [code, false]);
  assert.deepStrictEqual((await query("SELECT email, wallet FROM codes")).rows, [{ email: "owner@example.com", wallet: owner }]);
  // Sharing nothing new does not write the row
  const version = async () => (await query("SELECT xmin::text FROM codes WHERE code = $1", [code])).rows[0].xmin;
  const before = await version();
  const repeat = await call("POST", "/referrals/codes", keyA, { external_user_id: "u1", wallet: `0x${owner}` });
  assert.deepStrictEqual([repeat.body.code, repeat.body.created, await version()], [code, false, before]);
  // The same external id under another key is another partner's user
  const other = await call("POST", "/referrals/codes", keyB, { external_user_id: "u1" });
  assert.notStrictEqual(other.body.code, code);
  const quiet = (await call("POST", "/referrals/codes", keyA, { external_user_id: "u2" })).body.code;
  // A drawn code that is already another user's is drawn again
  const randomInt = crypto.randomInt;
  let draws = 0;
  (crypto as any).randomInt = (n: number) => (draws++ < 20 ? 0 : randomInt(n));
  const taken = (await call("POST", "/referrals/codes", keyB, { external_user_id: "u3" })).body.code;
  const redrawn = await call("POST", "/referrals/codes", keyB, { external_user_id: "u4" });
  (crypto as any).randomInt = randomInt;
  assert.strictEqual(taken, "AAAAAAAAAA");
  assert.deepStrictEqual([redrawn.status, redrawn.body.created, redrawn.body.code !== taken], [200, true, true]);

  // --- Signups (internal) ---
  assert.strictEqual((await call("POST", "/referrals/signups", keyA, { code, account: alice })).status, 401);
  // One spelling per endpoint: a path rule in front of the service matches all of it
  for (const path of ["/referrals/SIGNUPS", "/referrals/signups/", "//referrals/signups"]) {
    const res = await fetch(base + path, { method: "POST", headers: { Authorization: `Bearer ${keyInternal}`, "Content-Type": "application/json" }, body: JSON.stringify({ code, account: alice }) });
    assert.strictEqual(res.status, 404, path);
  }
  const signup = (account: string, c: string, email?: string, signed_up_at?: string) =>
    call("POST", "/referrals/signups", keyInternal, { code: c, account, email, signed_up_at }).then((r) => r.body.recorded);
  assert.strictEqual(await signup(owner, code), false, "the owner's wallet is not their referral");
  assert.strictEqual(await signup(bob, code, "OWNER@example.com"), false, "nor is the owner's email");
  assert.strictEqual(await signup(alice, "NOSUCHCODE"), false);
  assert.strictEqual((await call("POST", "/referrals/signups", keyInternal, { code, account: alice, signed_up_at: "earlier" })).status, 400);
  // A signup that arrives late is stored with the time the account signed up
  assert.strictEqual(await signup(alice, code.toLowerCase(), "alice@example.com", "2026-11-05T00:00:00Z"), true);
  assert.strictEqual(await signup(alice, other.body.code), false, "first code wins");
  assert.deepStrictEqual((await query("SELECT created_at FROM referrals")).rows, [{ created_at: new Date("2026-11-05T00:00:00Z") }]);

  // --- Commit: activity of referred accounts, and of anyone inside the grace period, once ---
  const ago = (days: number) => new Date(Date.now() - days * 86_400_000);
  const stored = async () => (await query("SELECT event_index FROM activity ORDER BY 1")).rows.map((r) => r.event_index);
  const at = (n: number): Position => ({ cursor: n, event: { address: "ee".repeat(20), blockHash: "b", eventIndex: n, blockNumber: n } });
  const state: State = { prices: new Map([["aa".repeat(20), 10n ** 18n]]), decimals: new Map(), pools: new Map(), dirtyPrices: new Set(["aa".repeat(20)]), dirtyPools: new Set() };
  const activities = [
    { blockHash: "b", eventIndex: 1, account: alice, blockTs: new Date("2026-11-10T00:00:00Z"), usdWad: 100555n * 10n ** 15n },
    { blockHash: "b", eventIndex: 2, account: alice, blockTs: new Date("2026-12-01T00:00:00Z"), usdWad: 7n * 10n ** 18n },
    { blockHash: "b", eventIndex: 3, account: bob, blockTs: ago(30), usdWad: 999n * 10n ** 18n },
    { blockHash: "b", eventIndex: 4, account: carol, blockTs: ago(0.01), usdWad: 5n * 10n ** 18n },
    { blockHash: "b", eventIndex: 5, account: bob, blockTs: ago(0.01), usdWad: 999n * 10n ** 18n },
  ];
  const asOf = new Date("2026-11-11T12:00:00Z");
  const start: Position = { cursor: 0, event: null };
  await commit(state, activities, start, at(5), asOf);
  assert.strictEqual(state.dirtyPrices.size, 0);
  // The position only moves from where the page was read: a second instance's page is refused whole
  await assert.rejects(commit(state, activities, start, at(9), asOf), /another instance/);
  // So is a page read from another event that has the position's row id on another node
  await assert.rejects(commit(state, activities, { cursor: 5, event: { ...at(5).event!, blockHash: "c" } }, at(9), asOf), /another instance/);
  assert.deepStrictEqual((await query("SELECT cursor::int FROM progress")).rows, [{ cursor: 5 }]);
  await commit(state, activities, at(5), at(5), asOf); // replay
  assert.deepStrictEqual(await stored(), [1, 2, 4, 5]);
  assert.deepStrictEqual((await query("SELECT price::text FROM prices")).rows, [{ price: "1000000000000000000" }]);

  // --- Endpoint 2: metrics ---
  const window = "from=2026-11-01T00:00:00Z&to=2026-12-01T00:00:00Z";
  assert.strictEqual((await call("GET", `/referrals/metrics?${window}`)).status, 401);
  assert.strictEqual((await call("GET", "/referrals/metrics?from=2026-11-01T00:00:00Z", keyA)).status, 400);
  assert.strictEqual((await call("GET", `/referrals/metrics?${window}&limit=0`, keyA)).status, 400);
  assert.strictEqual((await call("GET", `/referrals/metrics?${window}&cursor=%00`, keyA)).status, 400);
  const metrics = (await call("GET", `/referrals/metrics?${window}`, keyA)).body;
  assert.strictEqual(metrics.data_as_of, "2026-11-11T12:00:00.000Z");
  assert.strictEqual(metrics.next_cursor, null);
  const byCode = Object.fromEntries(metrics.codes.map((c: any) => [c.code, c]));
  // to is exclusive: the 2026-12-01T00:00:00Z event is outside the window
  assert.deepStrictEqual(byCode[code], { code, external_user_id: "u1", referrals: 1, traders: 1, volume_usd: "100.56", stakers: 0, staked_strato: "0.000000", unstaked_strato: "0.000000", staked_strato_days: "0.000000" });
  assert.deepStrictEqual(byCode[quiet], { code: quiet, external_user_id: "u2", referrals: 0, traders: 0, volume_usd: "0.00", stakers: 0, staked_strato: "0.000000", unstaked_strato: "0.000000", staked_strato_days: "0.000000" });
  assert.strictEqual(metrics.codes.length, 2, "only this key's codes");
  // A later window: the signup is outside it, the trade inside
  const december = (await call("GET", "/referrals/metrics?from=2026-12-01T00:00:00Z&to=2027-01-01T00:00:00Z", keyA)).body;
  const dec = december.codes.find((c: any) => c.code === code);
  assert.deepStrictEqual([dec.referrals, dec.traders, dec.volume_usd], [0, 1, "7.00"]);
  // Paging
  const page1 = (await call("GET", `/referrals/metrics?${window}&limit=1`, keyA)).body;
  assert.strictEqual(page1.codes.length, 1);
  assert.strictEqual(page1.next_cursor, page1.codes[0].code);
  const page2 = (await call("GET", `/referrals/metrics?${window}&limit=1&cursor=${page1.next_cursor}`, keyA)).body;
  assert.deepStrictEqual([page2.codes.length, page2.next_cursor], [1, null]);
  assert.notStrictEqual(page2.codes[0].code, page1.codes[0].code);

  // --- A signup recorded after the account's first events still counts them ---
  // (a signup time ahead of the clock is not taken: it would count in a later period)
  assert.strictEqual(await signup(carol, quiet, undefined, new Date(Date.now() + 2 * 86_400_000).toISOString()), true);
  const late = (await call("GET", `/referrals/metrics?from=${ago(1).toISOString()}&to=${ago(-1).toISOString()}`, keyA)).body;
  const lateCode = late.codes.find((c: any) => c.code === quiet);
  assert.deepStrictEqual([lateCode.referrals, lateCode.traders, lateCode.volume_usd], [1, 1, "5.00"]);
  // Past the grace period, only referred accounts' activity is kept
  await query("UPDATE activity SET block_ts = now() - interval '8 days' WHERE event_index IN (4, 5)");
  await prune();
  assert.deepStrictEqual(await stored(), [1, 2, 4]);

  // --- An external wallet confirms a referral ---
  const dave = "55".repeat(20);
  const walletCode = (await call("POST", "/referrals/codes", keyA, { external_user_id: "u5" })).body.code;
  // Asked first: only a known code, for a wallet that is neither its owner's nor referred already
  const claimable = (account: string, c: string) => call("GET", `/referrals/signups?code=${c}&account=${account}`, keyInternal).then((r) => r.body.claimable);
  assert.strictEqual((await call("GET", `/referrals/signups?code=${walletCode}&account=${dave}`, keyA)).status, 401);
  assert.deepStrictEqual(
    [await claimable(dave, walletCode.toLowerCase()), await claimable(dave, "NOSUCHCODE"), await claimable(owner, code), await claimable(alice, walletCode)],
    [true, false, false, false]
  );
  assert.strictEqual((await call("POST", "/referrals/signups", keyInternal, { code: walletCode, account: dave, since: "soon" })).status, 400);
  const confirmed = await call("POST", "/referrals/signups", keyInternal, { code: walletCode, account: dave, since: ago(0.5).toISOString() });
  assert.strictEqual(confirmed.body.recorded, true);
  assert.strictEqual(await claimable(dave, walletCode), false);
  const walletMetrics = async () => {
    const { codes } = (await call("GET", `/referrals/metrics?from=${ago(2).toISOString()}&to=${ago(-1).toISOString()}`, keyA)).body;
    const c = codes.find((x: any) => x.code === walletCode);
    return [c.referrals, c.traders, c.volume_usd];
  };
  // What the wallet did before it confirmed does not count, and until it does something after, it is not a referral
  await commit(state, [{ blockHash: "b", eventIndex: 6, account: dave, blockTs: ago(1), usdWad: 50n * 10n ** 18n }], at(5), at(6), asOf);
  assert.deepStrictEqual(await walletMetrics(), [0, 0, "0.00"]);
  await commit(state, [{ blockHash: "b", eventIndex: 7, account: dave, blockTs: ago(0.25), usdWad: 9n * 10n ** 18n }], at(6), at(7), asOf);
  assert.deepStrictEqual(await walletMetrics(), [1, 1, "9.00"]);

  // --- Staking: counted in STRATO, apart from traders and volume ---
  const erin = "66".repeat(20);
  const stakeCode = (await call("POST", "/referrals/codes", keyA, { external_user_id: "u6" })).body.code;
  await call("POST", "/referrals/signups", keyInternal, { code: stakeCode, account: erin, since: ago(0.5).toISOString() });
  // Times are counted back from one instant, which is also how far the chain has been read
  const read = new Date();
  const back = (days: number) => new Date(read.getTime() - days * 86_400_000);
  const stakeMetrics = async (from = back(2), to = back(-1)) => {
    const { codes } = (await call("GET", `/referrals/metrics?from=${from.toISOString()}&to=${to.toISOString()}`, keyA)).body;
    const c = codes.find((x: any) => x.code === stakeCode);
    return [c.referrals, c.traders, c.volume_usd, c.stakers, c.staked_strato, c.unstaked_strato, c.staked_strato_days];
  };
  // tenths of a STRATO, negative for an unstake
  const stake = (eventIndex: number, days: number, tenths: bigint) => ({ blockHash: "b", eventIndex, account: erin, blockTs: back(days), usdWad: 0n, stakeWad: tenths * 10n ** 17n });
  // A stake from before the wallet confirmed does not count, and an unstake does not make the wallet a referral
  await commit(state, [stake(8, 1, 1000n), stake(9, 0.3, -50n)], at(7), at(9), read);
  assert.deepStrictEqual(await stakeMetrics(), [0, 0, "0.00", 0, "0.000000", "5.000000", "0.000000"]);
  await commit(state, [stake(10, 0.2, 125n), stake(11, 0.1, 300n)], at(9), at(11), read);
  // Held over time: the 5 unstaked comes off what is staked next, so 7.5 STRATO for 0.1 days, then 37.5 up to where the chain has been read
  assert.deepStrictEqual(await stakeMetrics(), [1, 0, "0.00", 1, "42.500000", "5.000000", "4.500000"]);
  // A window holds only its own part of that time, and the balance it opens with was staked before it
  assert.strictEqual((await stakeMetrics(back(0.15), back(0.05)))[6], "2.250000");
  assert.strictEqual((await stakeMetrics(back(0.05), back(-1)))[6], "1.875000");
  assert.deepStrictEqual(await walletMetrics(), [1, 1, "9.00"], "another code's numbers are as they were");
  // A page of the version that read no stakes is refused, so it cannot move the position past them
  await assert.rejects(query("INSERT INTO progress (name, cursor, as_of) VALUES ('cirrus', 12, now()) ON CONFLICT (name) DO UPDATE SET cursor = EXCLUDED.cursor"), /reads_stakes/);

  // --- Status, for a monitor: no key, always 200, the state in the body ---
  const status = () => call("GET", "/status");
  await query("UPDATE progress SET as_of = now() - interval '10 minutes'");
  const behind = await status();
  assert.deepStrictEqual([behind.status, behind.body.status, behind.body.lag_seconds >= 600], [200, "behind", true]);
  // An answer is reused for a while, so the database is not read for every ask
  await query("UPDATE progress SET as_of = now()");
  assert.deepStrictEqual(await status(), behind);
  config.status.cacheMs = 0;
  const current = await status();
  assert.deepStrictEqual([current.status, current.body.status, current.body.lag_seconds <= 5, typeof current.body.data_as_of], [200, "ok", true, "string"]);

  // --- The poller keeps its place when another node answers ---
  // A node as its Cirrus serves it: the chain's events under row ids that
  // start at the node's own offset. An ask with nothing new fails, which
  // ends the poll and hands control back here.
  const [oracle, lendingPool, token] = ["0000000000000000000000000000000000001002", "0000000000000000000000000000000000001005", "aa".repeat(20)];
  const event = (block: number, hash: string, event_name: string, address: string, attributes: object) => ({
    address, block_hash: hash, block_number: String(block), event_index: 1, block_timestamp: ago(0.1).toISOString(), transaction_sender: alice, event_name, attributes,
  });
  const deposit = (block: number, hash = `h${block}`) => event(block, hash, "Deposited", lendingPool, { user: alice, asset: token, amount: "1000000000000000000" });
  let chain = [event(1, "h1", "PriceUpdated", oracle, { asset: token, price: "2000000000000000000" }), deposit(2), deposit(3)];
  let offset = 0;
  // A second node behind the same address, which answers every other ask
  let second: typeof chain | null = null;
  let asks = 0;
  const node = express()
    .get("/cirrus/search/BlockApps-Token", (_req, res) => res.json([{ address: token, customDecimals: 18 }]))
    .get("/cirrus/search/event", (req, res) => {
      // Each parameter as one string, however it was sent
      const q = Object.fromEntries(Object.entries(req.query).map(([name, value]) => [name, String(value)]));
      const rows = (second && asks++ % 2 ? second : chain).map((e, i) => ({ ...e, id: offset + i + 1 }));
      if (q.or) return res.json(rows.filter((r) => q.or.includes(`and(address.eq.${r.address},block_hash.eq.${r.block_hash},event_index.eq.${r.event_index})`)));
      if (q.order === "id.desc") return res.json(rows.slice(-1));
      const [op, from] = q.id.split(".");
      const page = rows.filter((r) => (op === "gte" ? r.id >= Number(from) : r.id > Number(from))).slice(0, Number(q.limit));
      if (op === "gte" && page.length === 1 && page[0].id === Number(from)) return res.status(503).json({});
      res.json(page);
    })
    .listen(0);
  Object.assign(config.cirrus, { nodeUrl: `http://127.0.0.1:${(node.address() as AddressInfo).port}`, pageSize: 2, intervalMs: 1 });
  const position = async () => (await query("SELECT cursor::int, block_hash FROM progress")).rows[0];
  const counted = async () => (await query("SELECT block_hash FROM activity ORDER BY block_hash")).rows.map((r) => r.block_hash);
  await query("TRUNCATE activity, prices, pools, progress");
  await assert.rejects(pollFromStoredPosition(), /503/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 3, block_hash: "h3" }, ["h2", "h3"]]);
  // Another node, where the same events have other row ids, and one more event: nothing is skipped or counted twice
  [chain, offset] = [[...chain, deposit(4)], 100];
  await assert.rejects(pollFromStoredPosition(), /503/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 104, block_hash: "h4" }, ["h2", "h3", "h4"]]);
  // A node that has not reached the position's block yet is waited for
  [chain, offset] = [chain.slice(0, 3), 7];
  await assert.rejects(pollFromStoredPosition(), /behind the position's block 4/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 104, block_hash: "h4" }, ["h2", "h3", "h4"]]);
  // Two nodes that answer in turn, one before the position's block and one past it, are not a rollback
  [chain, second, offset] = [[...chain, deposit(4), deposit(5)], chain, 0];
  await assert.rejects(pollFromStoredPosition(), /newest event, of block 5, is on one node and not on the next/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 104, block_hash: "h4" }, ["h2", "h3", "h4"]]);
  // A chain that was rolled back and went on without the position's event is read again from the start
  [chain, second, offset] = [[...chain.slice(0, 2), deposit(3, "x3"), deposit(4, "x4"), deposit(5, "x5")], null, 0];
  await assert.rejects(pollFromStoredPosition(), /again from the start/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 0, block_hash: null }, []]);
  await assert.rejects(pollFromStoredPosition(), /503/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 5, block_hash: "x5" }, ["h2", "x3", "x4", "x5"]]);
  // Another contract's event with the position's block and index (the genesis block numbers each contract's events from 1) is not the position's
  chain = [...chain, event(6, "h6", "PriceUpdated", oracle, { asset: token, price: "2000000000000000000" })];
  await assert.rejects(pollFromStoredPosition(), /503/);
  [chain, offset] = [[...chain, deposit(6), deposit(7)], -1];
  await assert.rejects(pollFromStoredPosition(), /503/);
  assert.deepStrictEqual([await position(), await counted()], [{ cursor: 7, block_hash: "h7" }, ["h2", "h6", "h7", "x3", "x4", "x5"]]);
  node.close();

  await pool.end();
  // Without its database the service still answers, and says so
  const unavailable = { status: 200, body: { status: "unavailable", data_as_of: null, lag_seconds: null } };
  assert.deepStrictEqual(await status(), unavailable);
  // Nor does a database that never answers hold the answer back
  (pool as any).query = () => new Promise(() => undefined);
  config.status.timeoutMs = 50;
  assert.deepStrictEqual(await status(), unavailable);
  server.close();
  console.log("db.test: OK");
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
