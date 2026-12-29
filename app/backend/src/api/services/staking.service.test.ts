import assert from "node:assert/strict";
import test from "node:test";
import { StratoError } from "../../errors/StratoError";
import { authorizationDigest, findOperatedValidator, mapRegistryRevert, profileText, splitSignature } from "./stakingAuthorization";

// Pinned by tests/Staking/ValidatorRegistry.test.sol (it_matches_off_chain_digests_and_recovers_real_signatures).
const VECTOR = {
  chainId: 114784819836269n, // helium's network ID
  registry: "0x1111111111111111111111111111111111111111",
  validator: "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266",
  operator: "0x2222222222222222222222222222222222222222",
  nonce: 7n,
  digest: "0xba7b553d0f1ae8dada79984723ddf311b90c9d0e84c6eb16a19445aa557d0d27",
};

test("authorization digest matches the contract's packed encoding", () => {
  assert.equal(authorizationDigest(VECTOR.chainId, VECTOR.registry, VECTOR.validator, VECTOR.operator, VECTOR.nonce), VECTOR.digest);
  // Prefix-less lowercase addresses (the service's normalised form) hash the same.
  assert.equal(
    authorizationDigest(VECTOR.chainId, VECTOR.registry.slice(2), VECTOR.validator.slice(2).toLowerCase(), VECTOR.operator.slice(2), VECTOR.nonce),
    VECTOR.digest
  );
  // The nonce is 32 bytes of the preimage: changing it changes the digest.
  assert.notEqual(authorizationDigest(VECTOR.chainId, VECTOR.registry, VECTOR.validator, VECTOR.operator, 0n), VECTOR.digest);
  // So is the chain id: a consent signed for one network does not verify on another.
  assert.notEqual(authorizationDigest(33056204878082667n, VECTOR.registry, VECTOR.validator, VECTOR.operator, VECTOR.nonce), VECTOR.digest);
});

const R = "b5eefa7d20ec97007bd0fb457ac8da3140d90a4f163337c3de9778650b83d121";
const S = "545274b8ace3c5a2044b42023d102bdc9cce776288710f2d4a09ef1751ba939f";

test("splitSignature accepts r||s||v with v as 0/1 or 27/28 and returns decimal r, s", () => {
  for (const [vHex, vDec] of [["00", "0"], ["01", "1"], ["1b", "27"], ["1c", "28"]]) {
    const split = splitSignature(`0x${R}${S}${vHex}`);
    assert.ok(split);
    assert.equal(split.v, vDec);
    assert.equal(split.r, BigInt(`0x${R}`).toString());
    assert.equal(split.s, BigInt(`0x${S}`).toString());
  }
  // Prefix optional, surrounding whitespace tolerated.
  assert.deepEqual(splitSignature(` ${R}${S}1b `), splitSignature(`0x${R}${S}1b`));
});

test("splitSignature treats an absent signature as null and rejects malformed ones", () => {
  assert.equal(splitSignature(undefined), null);
  assert.equal(splitSignature(null), null);
  assert.equal(splitSignature(""), null);
  assert.throws(() => splitSignature(`0x${R}${S}`), /130 hex characters/);          // 128: v missing
  assert.throws(() => splitSignature(`0x${R}${S}1b00`), /130 hex characters/);      // 132: too long
  assert.throws(() => splitSignature(`0x${R}${S}zz`), /130 hex characters/);        // not hex
  assert.throws(() => splitSignature(`0x${R}${S}02`), /v must be 0, 1, 27 or 28/);  // bad recovery id
  try {
    splitSignature(`0x${R}${S}05`);
    assert.fail("expected a throw");
  } catch (error: any) {
    assert.equal(error.statusCode, 400);
  }
});

test("mapRegistryRevert translates the registry's consent reverts and keeps the original text", () => {
  const cases: [string, number, RegExp][] = [
    ["VR: validator did not authorize operator", 409, /Authorization invalid or already used/],
    ["VR: already registered", 409, /already listed/],
    ["VR: same operator", 409, /already operate/],
    ["VR: validator missing", 404, /not listed/],
  ];
  for (const [revert, status, message] of cases) {
    const original = new StratoError(`Transaction failed: revert ${revert}`, 400);
    const mapped = mapRegistryRevert(original) as any;
    assert.notEqual(mapped, original);
    assert.ok(mapped instanceof StratoError);
    assert.equal(mapped.status, status);
    assert.match(mapped.message, message);
    assert.equal((mapped as any).detail, original.message);
  }
});

test("mapRegistryRevert passes every other error through unchanged", () => {
  const other = new StratoError("Insufficient gas fee coverage", 400);
  assert.equal(mapRegistryRevert(other), other);
  const plain = new Error("network down");
  assert.equal(mapRegistryRevert(plain), plain);
  assert.equal(mapRegistryRevert("VR: staking missing"), "VR: staking missing");
  assert.equal(mapRegistryRevert(undefined), undefined);
});

test("findOperatedValidator returns the active record the account operates, case- and prefix-insensitive", () => {
  const records = [
    { validator: "aaaa000000000000000000000000000000000001", operator: "7b1f8cd02cd09ab9510e30fc8e15ff898a639771", active: true },
    { validator: "aaaa000000000000000000000000000000000002", operator: "3b23c91aedc1c0f4ad442c7248f6e49cc1547c1d", active: false },
    { validator: "aaaa000000000000000000000000000000000003", operator: "3b23c91aedc1c0f4ad442c7248f6e49cc1547c1d", active: true },
  ];
  assert.equal(findOperatedValidator(records, "0x3B23C91AEDC1C0F4AD442C7248F6E49CC1547C1D")?.validator, "aaaa000000000000000000000000000000000003");
  assert.equal(findOperatedValidator(records, "7b1f8cd02cd09ab9510e30fc8e15ff898a639771")?.validator, "aaaa000000000000000000000000000000000001");
  // Inactive (delisted) records do not count.
  assert.equal(findOperatedValidator(records.filter((r) => !r.active), "3b23c91aedc1c0f4ad442c7248f6e49cc1547c1d"), null);
  // Nobody / empty input.
  assert.equal(findOperatedValidator(records, "0x2222222222222222222222222222222222222222"), null);
  assert.equal(findOperatedValidator([], "0x3b23c91aedc1c0f4ad442c7248f6e49cc1547c1d"), null);
  assert.equal(findOperatedValidator(records, ""), null);
});

test("profileText blanks the forty-zero placeholder Cirrus emits for unset strings", () => {
  assert.equal(profileText("0000000000000000000000000000000000000000"), "");
  assert.equal(profileText("0x0000000000000000000000000000000000000000"), "");
  assert.equal(profileText(undefined), "");
  assert.equal(profileText(null), "");
  assert.equal(profileText("ipfs://meta"), "ipfs://meta");
  assert.equal(profileText("node1-0c4cecae296c33f71f9a6e6fb57f418f9d5f7e82"), "node1-0c4cecae296c33f71f9a6e6fb57f418f9d5f7e82");
});

// The candidates reconcileSet is handed, read back from the transaction the service posts.
// The validators below are every way a listed record can look eligible and still not be
// StratoStaking.isWaiter, beside two that are.
const reconcileCandidates = async (t: any, governanceSyncEnabled: boolean): Promise<{ candidates: string[]; governanceReads: number }> => {
  // The service reads its configuration when it is first imported.
  process.env.OAUTH_DISCOVERY_URL ??= "http://localhost/discovery";
  process.env.NODE_URL ??= "http://localhost";
  const { bloc, strato } = await import("../../utils/appApiHelper");
  const config = await import("../../config/config");
  const fees = await import("./fees.service");
  const { reconcileStratoValidatorSet } = await import("./staking.service");

  const staking = "5".repeat(40);
  const governance = "0".repeat(37) + "100";
  const [matureSmall, immatureBond, immatureDelegation, matureLarge, pinnedOut, seated] = ["c", "d", "e", "f", "1", "2"].map((c) => c.repeat(40));
  const stake = (units: number) => (BigInt(units) * 10n ** 18n).toString();
  // A delay longer than the clock: the chain is in window 0 of generation 1 throughout.
  const window = (1n << 64n).toString();
  const record = (selfBond: number, delegatedStake = 0) => ({ exists: true, active: true, selfBond: stake(selfBond), delegatedStake: stake(delegatedStake) });

  const previousStaking = config.stratoStaking;
  (config as any).stratoStaking = staking;
  t.after(() => {
    (config as any).stratoStaking = previousStaking;
  });

  let governanceReads = 0;
  t.mock.method(bloc, "get", (async (_token: string, path: string) => {
    if (path.includes(staking)) {
      return {
        status: 200,
        data: {
          creditBlockReward: "function (address) returns ()",
          governance,
          governanceSyncEnabled,
          maxBatchSize: "2",
          minStake: stake(1000),
          selfBondMinimum: stake(1000),
          stakeDelaySeconds: (10n ** 12n).toString(),
          stakeDelayGeneration: "1",
          isValidator: { [seated]: true },
          operators: {
            [matureSmall]: record(1000),
            [immatureBond]: record(5000),
            [immatureDelegation]: record(1000, 9000),
            [matureLarge]: record(2000),
            [pinnedOut]: record(3000),
            [seated]: record(4000),
          },
          pendingSelfBond: { [immatureBond]: { newWindow: window, newAmount: stake(5000), oldWindow: "0", oldAmount: "0" } },
          pendingWeight: { [immatureBond]: { [window]: stake(5000) }, [immatureDelegation]: { [window]: stake(9000) } },
        },
      };
    }
    if (path.includes(governance)) {
      governanceReads += 1;
      return { status: 200, data: { pinnedOut: { [pinnedOut]: true, [matureLarge]: false } } };
    }
    throw new Error(`Unexpected node read: ${path}`);
  }) as any);
  t.mock.method(fees, "ensureFeeCoverage", async () => {});

  const posted: any[] = [];
  t.mock.method(strato, "post", (async (_token: string, _path: string, body: any) => {
    posted.push(body.txs[0].payload);
    return { status: 200, data: [{ status: "Success", hash: "0xreconcile" }] };
  }) as any);

  await reconcileStratoValidatorSet("access-token", "9".repeat(40));
  assert.equal(posted.length, 1);
  assert.equal(posted[0].method, "reconcileSet");
  assert.equal(posted[0].contractAddress, staking);
  return { candidates: posted[0].args.candidates, governanceReads };
};

test("reconcile hands the contract its own waiters, by voting weight, before cutting to the batch size", async (t) => {
  // Not the unmatured bond (5000), not the validator pinned out (3000), not the seated one
  // (4000). The 9000 still waiting behind the fifth does not rank it above a matured 2000;
  // it ties the other 1000 on voting weight and the lower address goes first.
  const { candidates, governanceReads } = await reconcileCandidates(t, true);
  assert.deepEqual(candidates, ["f".repeat(40), "c".repeat(40)]);
  assert.equal(governanceReads, 1);
});

test("reconcile reads no pins while the governance link is off, as the contract reads none", async (t) => {
  const { candidates, governanceReads } = await reconcileCandidates(t, false);
  assert.deepEqual(candidates, ["1".repeat(40), "f".repeat(40)]);
  assert.equal(governanceReads, 0);
});

test("staking info counts the operator's self-bond in their position, at the rate it earns", async (t) => {
  process.env.OAUTH_DISCOVERY_URL ??= "http://localhost/discovery";
  process.env.NODE_URL ??= "http://localhost";
  const { bloc, cirrus } = await import("../../utils/appApiHelper");
  const config = await import("../../config/config");
  const { getStratoStakingInfo } = await import("./staking.service");

  const staking = "6".repeat(40);
  const [user, owned, other] = ["a", "b", "c"].map((c) => c.repeat(40));
  const stake = (units: number) => (BigInt(units) * 10n ** 18n).toString();

  const previousStaking = config.stratoStaking;
  (config as any).stratoStaking = staking;
  t.after(() => {
    (config as any).stratoStaking = previousStaking;
  });

  t.mock.method(bloc, "get", (async () => ({
    status: 200,
    data: {
      creditBlockReward: "function (address) returns ()",
      maxCommissionBps: "2000",
      operators: {
        [owned]: { exists: true, active: true, operator: user, commissionBps: "1000", selfBond: stake(3000), delegatedStake: stake(650) },
        [other]: { exists: true, active: true, selfBond: stake(6300), delegatedStake: stake(1000) },
      },
      delegatedStake: { [user]: { [other]: stake(1000) } },
    },
  })) as any);
  // A week's block rewards of 7 each: 10% a year on the 3650 behind `owned`, 5% on the 7300 behind `other`.
  t.mock.method(cirrus, "get", (async (_token: string, _path: string, options: any) => ({
    data: options.params.event_name?.includes("BlockRewardCredited")
      ? [owned, other].map((validator) => ({ validator, amount: stake(7) }))
      : [],
  })) as any);

  const info = await getStratoStakingInfo("access-token", user);
  assert.equal(info.userTotalStake, stake(4000));
  // 3000 of self-bond at the full 10% (no commission on it) and 1000 delegated at 5%.
  assert.equal(info.estimatedApy, "8.75");
});

// ---- v2 realized and expected APY ----

const UNIT = 10n ** 18n;
const units = (n: number | bigint) => (BigInt(n) * UNIT).toString();
const cirrusTime = (epochSeconds: number) => new Date(epochSeconds * 1000).toISOString().replace("T", " ").replace(/\.\d{3}Z$/, " UTC");

// Points the service at `staking` (a fresh address per test, so no cached snapshot or reward
// history carries over), serves `state` from bloc (a function is read on every bloc read),
// any other contract from `blocByAddress` (an Error fails that read), and routes Cirrus
// Event reads to `events`.
const mockV2 = async (
  t: any,
  staking: string,
  state: Record<string, any> | (() => Record<string, any>),
  events: (params: Record<string, any>) => any[] | Promise<any[]>,
  blocByAddress: Record<string, Record<string, any> | Error> = {}
) => {
  process.env.OAUTH_DISCOVERY_URL ??= "http://localhost/discovery";
  process.env.NODE_URL ??= "http://localhost";
  const { bloc, cirrus } = await import("../../utils/appApiHelper");
  const config = await import("../../config/config");
  const service = await import("./staking.service");

  const previousStaking = config.stratoStaking;
  (config as any).stratoStaking = staking;
  t.after(() => {
    (config as any).stratoStaking = previousStaking;
  });

  t.mock.method(bloc, "get", (async (_token: string, path: string) => {
    const other = Object.entries(blocByAddress).find(([address]) => path.includes(address));
    if (other) {
      if (other[1] instanceof Error) throw other[1];
      return { status: 200, data: other[1] };
    }
    const current = typeof state === "function" ? state() : state;
    return { status: 200, data: { creditBlockReward: "function (address) returns ()", ...current } };
  }) as any);
  const eventReads: Record<string, any>[] = [];
  t.mock.method(cirrus, "get", (async (_token: string, path: string, options: any) => {
    const params = options?.params || {};
    if (!path.toLowerCase().includes("event") || params.or) return { data: [] };
    eventReads.push(params);
    return { data: await events(params) };
  }) as any);
  return { service, eventReads };
};

const REWARD_HALF_WEEK = 7 * 24 * 60 * 60 / 2;

const isStakeEventRead = (params: Record<string, any>) => String(params.event_name || "").includes("StakeMoved");
const isRewardRead = (params: Record<string, any>) => String(params.event_name || "").includes("ProductionRewarded");

test("realized APY divides each part of the week's rewards by the stake the validator had then", async (t) => {
  // The Dec 29 2026 mainnet transfers: 300,000 STRATO leaves jRexNode, 100,000 lands on each
  // of the other three, half way through the week (moved together, as a refile would).
  const [jrex, wongway, lambda, cirrusly] = ["a1", "b2", "c3", "d4"].map((c) => c.repeat(20));
  const before: Record<string, number> = { [jrex]: 1_357_015, [wongway]: 321_508, [lambda]: 318_913, [cirrusly]: 89_349 };
  const after: Record<string, number> = { [jrex]: 1_057_015, [wongway]: 421_508, [lambda]: 418_913, [cirrusly]: 189_349 };
  const moveTime = Math.floor(Date.now() / 1000) - REWARD_HALF_WEEK;
  // Every validator earns the same 0.0007 STRATO per staked STRATO in each half: 7.30% a year.
  const perUnitPerHalf = 7n * 10n ** 14n;

  const { service, eventReads } = await mockV2(t, "3".repeat(40), {
    operators: Object.fromEntries(Object.entries(after).map(([validator, stake]) => [validator, { exists: true, active: true, selfBond: units(stake), delegatedStake: "0" }])),
    isValidator: Object.fromEntries(Object.keys(after).map((validator) => [validator, true])),
  }, (params) => {
    if (isStakeEventRead(params)) {
      return [wongway, lambda, cirrusly].map((to, i) => ({
        id: 10 + i,
        event_name: "StakeMoved",
        block_timestamp: cirrusTime(moveTime),
        attributes: { user: "e".repeat(40), fromValidator: jrex, toValidator: to, amount: units(100_000) },
      }));
    }
    if (isRewardRead(params)) {
      // The first half is bounded above by the move (an `and` filter); the second is open.
      const stakes = params.and ? before : after;
      return Object.entries(stakes).map(([validator, stake]) => ({ validator, amount: (BigInt(stake) * perUnitPerHalf).toString() }));
    }
    return [];
  });

  const info = await service.getStratoStakingInfo("access-token");
  const apyOf = (validator: string) => info.validators.find((v) => v.address === validator)?.estimatedApy;
  // The transfers no longer move anyone's realized APY: all four earned 7.30%.
  for (const validator of [jrex, wongway, lambda, cirrusly]) assert.equal(apyOf(validator), "7.30");
  // Today's stake as the denominator would have shown jRexNode up and Cirrus-ly down.
  const currentStakeApy = (validator: string) =>
    ((Number(before[validator]) + Number(after[validator])) * 0.0007 * 365 / 7 / Number(after[validator]) * 100).toFixed(2);
  assert.equal(currentStakeApy(jrex), "8.34");
  assert.equal(currentStakeApy(cirrusly), "5.37");
  // The network figure (shown with no stake held) is the same 7.30%.
  assert.equal(info.estimatedApy, "7.30");
  assert.equal(await service.getStratoStakingNetworkApy("access-token"), "7.30");
  // One reward sum per half, cut at the move: (since, move] and (move, ...).
  const rewardReads = eventReads.filter(isRewardRead);
  assert.equal(rewardReads.length, 2);
  assert.match(rewardReads[0].and, new RegExp(`^\\(block_timestamp\\.gte\\.[^,]+,block_timestamp\\.lte\\.${cirrusTime(moveTime)}\\)$`));
  assert.equal(rewardReads[1].block_timestamp, `gt.${cirrusTime(moveTime)}`);
  // The week's stake events, then (once for the snapshot both calls share) those indexed since.
  assert.deepEqual(eventReads.filter(isStakeEventRead).map((params) => params.id), [undefined, "gt.12"]);
});

test("with no stake events in the week realized APY is the week's rewards over today's stake", async (t) => {
  const [a, b] = ["a5", "b6"].map((c) => c.repeat(20));
  const { service, eventReads } = await mockV2(t, "4".repeat(40), {
    maxCommissionBps: "2000",
    operators: {
      [a]: { exists: true, active: true, commissionBps: "1000", selfBond: units(3000), delegatedStake: units(650) },
      [b]: { exists: true, active: true, selfBond: units(6300), delegatedStake: units(1000) },
    },
  }, (params) => (isRewardRead(params) ? [a, b].map((validator) => ({ validator, amount: units(7) })) : []));

  const info = await service.getStratoStakingInfo("access-token");
  // 7 a week on 3650 is 10% gross, 9% after a's 10% commission; 7 on 7300 is 5%.
  assert.deepEqual(info.validators.map((v) => v.estimatedApy), ["9.00", "5.00"]);
  // 14 a week over 10,950 of rewardable stake.
  assert.equal(info.estimatedApy, "6.66");
  // A single, unbounded reward read, as before.
  assert.deepEqual(eventReads.filter(isRewardRead).map((params) => params.and), [undefined]);
});

test("every stake event is undone when the week's stake is rebuilt, back to the stake it started from", async () => {
  process.env.OAUTH_DISCOVERY_URL ??= "http://localhost/discovery";
  process.env.NODE_URL ??= "http://localhost";
  const { stakeChangesOf, segmentBoundaries, realizedYields } = await import("./staking.service");

  const [v, w] = ["f7", "08"].map((c) => c.repeat(20));
  const since = 1_800_000_000;
  const until = since + 7 * 24 * 60 * 60;
  const start: Record<string, bigint> = { [v]: 1000n * UNIT, [w]: 400n * UNIT };
  const rows: any[] = [
    { event_name: "Staked", attributes: { user: "1", validator: v, amount: units(500) } },
    { event_name: "SelfBonded", attributes: { operator: "2", validator: w, amount: units(100) } },
    { event_name: "UnbondingStarted", attributes: { user: "1", validator: v, requestId: "0", amount: units(200), releaseTime: "0" } },
    { event_name: "StakeMoved", attributes: { user: "1", fromValidator: v, toValidator: w, amount: units(300) } },
    // Some Cirrus versions hand attributes back as JSON text.
    { event_name: "SelfBondUnbondingStarted", attributes: JSON.stringify({ operator: "2", validator: w, requestId: "1", amount: units(50), releaseTime: "0" }) },
    // A refile: one delegator's stake split over two records in one transaction.
    { event_name: "StakeMoved", attributes: { user: "3", fromValidator: w, toValidator: v, amount: units(120) } },
    { event_name: "StakeMoved", attributes: { user: "3", fromValidator: w, toValidator: v, amount: units(80) } },
    // Not a stake change.
    { event_name: "CommissionUpdated", attributes: { validator: v, oldCommissionBps: "0", newCommissionBps: "500" } },
  ].map((row, i) => ({ id: i, block_timestamp: cirrusTime(since + 3600 * (i < 6 ? i + 1 : 6)), ...row }));

  // Apply the events forwards to get today's stake and the stake in each segment.
  const changes = rows.flatMap(stakeChangesOf);
  assert.equal(changes.length, 10);
  const cuts = [since, ...segmentBoundaries(since, until, changes.map((change) => change.time)), until];
  assert.equal(cuts.length, 8); // six distinct times inside the window: seven segments
  const stakeAt = (time: number) => {
    const stake = { ...start };
    for (const change of changes) if (change.time <= time) stake[change.validator] += change.delta;
    return stake;
  };
  const current = stakeAt(until);
  assert.deepEqual(current, { [v]: 1200n * UNIT, [w]: 550n * UNIT });

  // Each segment credits each validator exactly 1/1000 of the stake it had then. If any
  // event were missed when walking back from today, some segment would divide by the wrong
  // stake and the total would not be exactly 7/1000.
  const segments = cuts.slice(0, -1).map((segStart, i) => {
    const stake = stakeAt(segStart);
    return { start: segStart, end: cuts[i + 1], credited: new Map([[v, stake[v] / 1000n], [w, stake[w] / 1000n]]) };
  });
  const yields = realizedYields({ since, until, changes, segments }, new Map(Object.entries(current)));
  for (const validator of [v, w]) {
    const ratio = yields.get(validator)!;
    assert.equal(ratio.num * 1000n, ratio.den * 7n, validator);
  }
  // No stake today, no realized APY.
  assert.equal(realizedYields({ since, until, changes, segments }, new Map([[v, 0n]])).size, 0);
});

test("a busy week is cut into at most 48 segments", async () => {
  process.env.OAUTH_DISCOVERY_URL ??= "http://localhost/discovery";
  process.env.NODE_URL ??= "http://localhost";
  const { segmentBoundaries } = await import("./staking.service");
  const since = 1_800_000_000;
  const until = since + 7 * 24 * 60 * 60;
  const times = Array.from({ length: 5000 }, (_, i) => since + 1 + i * 120);
  const cuts = segmentBoundaries(since, until, times);
  assert.ok(cuts.length <= 47, `${cuts.length} cuts`);
  assert.ok(cuts.every((cut, i) => cut > since && cut < until && (i === 0 || cut > cuts[i - 1])));
  // Below the cap every change time is a cut, once.
  assert.deepEqual(segmentBoundaries(since, until, [since + 10, since + 5, since + 10, since, until]), [since + 5, since + 10]);
});

test("expected APY shares the emission by voting weight, so stake still waiting lowers it", async (t) => {
  const [matured, waiting, outside] = ["a9", "b0", "c1"].map((c) => c.repeat(20));
  const user = "d2".repeat(20);
  // A delay longer than the clock: the chain is in window 0 of generation 1 throughout.
  const window = (1n << 64n).toString();
  const state = {
    maxCommissionBps: "2000",
    stakeDelaySeconds: (10n ** 12n).toString(),
    stakeDelayGeneration: "1",
    // S0 equal to the set's 2000 of stake and R equal to R0: 200 STRATO a year.
    emissionStartTime: "1",
    emissionRateE0: units(200),
    emissionStakeS0: units(2000),
    emissionReserveR0: units(1_000_000),
    emissionReserve: units(1_000_000),
    operators: {
      [matured]: { exists: true, active: true, selfBond: units(900), delegatedStake: units(100) },
      [waiting]: { exists: true, active: true, commissionBps: "1000", selfBond: units(1000), delegatedStake: "0" },
      [outside]: { exists: true, active: true, selfBond: units(5000), delegatedStake: "0" },
    },
    isValidator: { [matured]: true, [waiting]: true },
    pendingWeight: { [waiting]: { [window]: units(500) } },
    delegatedStake: { [user]: { [matured]: units(100) } },
  };

  const scheduled = await mockV2(t, "7".repeat(40), state, () => []);
  const info = await scheduled.service.getStratoStakingInfo("access-token", user);
  const expectedOf = (validator: string) => info.validators.find((v) => v.address === validator)?.expectedApy;
  // Voting weights 1000 and 500: two thirds of 200 a year on 1000 of stake is 13.33%; the
  // other third on 1000, less 10% commission, is 6.00% (6.66% gross).
  assert.equal(expectedOf(matured), "13.33");
  assert.equal(expectedOf(waiting), "6.00");
  // Not in the consensus set: produces nothing.
  assert.equal(expectedOf(outside), "0.00");
  // The user's 100 behind `matured`.
  assert.equal(info.expectedApy, "13.33");
  // Nothing was credited this week: no realized figure, without failing the expected one.
  assert.equal(info.estimatedApy, "-");

  // No schedule committed: nothing expected anywhere.
  const unscheduled = await mockV2(t, "8".repeat(40), { ...state, emissionStartTime: "0" }, () => []);
  const none = await unscheduled.service.getStratoStakingInfo("access-token", user);
  assert.deepEqual(none.validators.map((v) => v.expectedApy), ["0.00", "0.00", "0.00"]);
  assert.equal(none.expectedApy, "-");
});

test("a Cirrus failure leaves the APYs unknown instead of failing the page, and is not cached", async (t) => {
  const validator = "e3".repeat(20);
  let failing = true;
  const { service } = await mockV2(t, "2".repeat(40), {
    operators: { [validator]: { exists: true, active: true, selfBond: units(3650), delegatedStake: "0" } },
  }, (params) => {
    if (failing) throw new Error("cirrus down");
    return isRewardRead(params) ? [{ validator, amount: units(7) }] : [];
  });

  const info = await service.getStratoStakingInfo("access-token");
  // Unknown, not "earned nothing".
  assert.equal(info.validators[0].estimatedApy, "-");
  assert.equal(info.estimatedApy, "-");
  assert.equal(await service.getStratoStakingNetworkApy("access-token"), null);

  failing = false;
  const recovered = await service.getStratoStakingInfo("access-token");
  assert.equal(recovered.validators[0].estimatedApy, "10.00");
});

// Reward rows as Cirrus would filter and sum them for a reward read's block_timestamp bounds.
const sumRewards = (rows: Array<{ validator: string; amount: bigint; time: number }>, params: Record<string, any>) => {
  const filters = `${params.block_timestamp ? `block_timestamp.${params.block_timestamp}` : ""},${params.and || ""}`;
  const bounds = [...filters.matchAll(/block_timestamp\.(gte|gt|lte|lt)\.([^,)]+)/g)]
    .map(([, op, value]) => ({ op, time: new Date(value).getTime() / 1000 }));
  const within = (time: number) => bounds.every(({ op, time: bound }) =>
    op === "gte" ? time >= bound : op === "gt" ? time > bound : op === "lte" ? time <= bound : time < bound);
  const sums = new Map<string, bigint>();
  for (const row of rows) if (within(row.time)) sums.set(row.validator, (sums.get(row.validator) || 0n) + row.amount);
  return [...sums].map(([validator, amount]) => ({ validator, amount: amount.toString() }));
};

test("a reward in the same second as a stake change is divided by the stake from before it", async (t) => {
  // processBlock pays the block's producer inside the first transaction's fee payment, before
  // any transaction body: a block that stakes is paid on the stake from before it.
  const validator = "f1".repeat(20);
  const now = Math.floor(Date.now() / 1000);
  const stakeTime = now - REWARD_HALF_WEEK;
  // 0.0007 per staked STRATO at the staking block (on 1000) and again later (on 2000): 7.30%.
  const rewards = [
    { validator, amount: 1000n * 7n * 10n ** 14n, time: stakeTime },
    { validator, amount: 2000n * 7n * 10n ** 14n, time: stakeTime + 3600 },
  ];
  const { service } = await mockV2(t, "1".repeat(40), {
    operators: { [validator]: { exists: true, active: true, selfBond: units(1000), delegatedStake: units(1000) } },
  }, (params) => {
    if (isStakeEventRead(params)) {
      return params.id ? [] : [{
        id: 1,
        event_name: "Staked",
        block_timestamp: cirrusTime(stakeTime),
        attributes: { user: "e".repeat(40), validator, amount: units(1000) },
      }];
    }
    return isRewardRead(params) ? sumRewards(rewards, params) : [];
  });

  const info = await service.getStratoStakingInfo("access-token");
  // Dividing the staking block's reward by the 2000 after it would show 5.47%.
  assert.equal(info.validators[0].estimatedApy, "7.30");
});

test("stake that arrives after the week's history was read does not change the week's realized APY", async (t) => {
  const validator = "f2".repeat(20);
  const now = Math.floor(Date.now() / 1000);
  // 7 a week on 3650: 10%.
  const rewards = [{ validator, amount: 7n * UNIT, time: now - 3600 }];
  let stake = 3650;
  const stakeEvents: any[] = [];
  const { service, eventReads } = await mockV2(t, "0".repeat(39) + "1", () => ({
    operators: { [validator]: { exists: true, active: true, selfBond: units(stake), delegatedStake: "0" } },
  }), (params) => {
    if (isStakeEventRead(params)) return [...stakeEvents];
    return isRewardRead(params) ? sumRewards(rewards, params) : [];
  });

  assert.equal((await service.getStratoStakingInfo("access-token")).validators[0].estimatedApy, "10.00");
  const historyReads = eventReads.filter(isRewardRead).length;

  // Someone doubles the stake; the page reads fresh state right after the write while the
  // history is still cached.
  stake = 7300;
  stakeEvents.push({
    id: 5,
    event_name: "Staked",
    block_timestamp: cirrusTime(Math.floor(Date.now() / 1000)),
    attributes: { user: "e".repeat(40), validator, amount: units(3650) },
  });
  const after = await service.getStratoStakingInfo("access-token", undefined, true);
  assert.equal(after.validators[0].totalStake, units(7300));
  // Not halved to 5%.
  assert.equal(after.validators[0].estimatedApy, "10.00");
  assert.equal(eventReads.filter(isRewardRead).length, historyReads);
});

// Two seated validators with 1000 each, both matured, and 200 STRATO a year of emission.
const expectedState = (matured: string, lagging: string, governance: string, governanceSyncEnabled: boolean) => ({
  maxCommissionBps: "2000",
  governance,
  governanceSyncEnabled,
  emissionStartTime: "1",
  emissionRateE0: units(200),
  emissionStakeS0: units(2000),
  emissionReserveR0: units(1_000_000),
  emissionReserve: units(1_000_000),
  operators: {
    [matured]: { exists: true, active: true, selfBond: units(1000), delegatedStake: "0" },
    [lagging]: { exists: true, active: true, commissionBps: "1000", selfBond: units(1000), delegatedStake: "0" },
  },
  isValidator: { [matured]: true, [lagging]: true },
});

test("expected APY follows the proposer weights governance has published", async (t) => {
  const [matured, lagging, held] = ["a3", "b4", "c5"].map((c) => c.repeat(20));
  const governance = "0".repeat(37) + "200";
  // `lagging` matured 500 more since its last sync, which governance has not seen (and the
  // stake quantum rounds what it holds); a validator governance seated itself also draws.
  const governanceState = {
    validatorMap: { [matured]: "1", [lagging]: "2", [held]: "3" },
    validatorStake: { [matured]: units(1000), [lagging]: units(500), [held]: units(500) },
    stakingManaged: { [matured]: true, [lagging]: true },
  };
  const { service } = await mockV2(t, "0".repeat(39) + "2", expectedState(matured, lagging, governance, true), () => [], { [governance]: governanceState });

  const info = await service.getStratoStakingInfo("access-token");
  const expectedOf = (validator: string) => info.validators.find((v) => v.address === validator)?.expectedApy;
  // Half of the draw: 100 a year on 1000. A quarter: 50 on 1000, less 10% commission.
  assert.equal(expectedOf(matured), "10.00");
  assert.equal(expectedOf(lagging), "4.50");
});

test("expected APY falls back to the staking contract's voting weights without published ones", async (t) => {
  const [matured, lagging] = ["a6", "b7"].map((c) => c.repeat(20));
  const governance = "0".repeat(37) + "300";
  const governanceState = {
    validatorMap: { [matured]: "1", [lagging]: "2" },
    validatorStake: { [matured]: units(1000), [lagging]: units(500) },
  };
  // Even voting weights: 100 a year on 1000 each, the second less 10% commission.
  const even = ["10.00", "9.00"];

  const linkOff = await mockV2(t, "0".repeat(39) + "3", expectedState(matured, lagging, governance, false), () => [], { [governance]: governanceState });
  assert.deepEqual((await linkOff.service.getStratoStakingInfo("access-token")).validators.map((v) => v.expectedApy), even);

  const unreadable = await mockV2(t, "0".repeat(39) + "4", expectedState(matured, lagging, governance, true), () => [], { [governance]: new Error("bloc down") });
  assert.deepEqual((await unreadable.service.getStratoStakingInfo("access-token")).validators.map((v) => v.expectedApy), even);
});

test("a failed read of the stake events since the history leaves realized APY unknown too", async (t) => {
  const [paid, unpaid] = ["e4", "e5"].map((c) => c.repeat(20));
  let tailFails = true;
  const now = Math.floor(Date.now() / 1000);
  const { service, eventReads } = await mockV2(t, "0".repeat(39) + "5", {
    operators: {
      [paid]: { exists: true, active: true, selfBond: units(3650), delegatedStake: "0" },
      [unpaid]: { exists: true, active: true, selfBond: units(1000), delegatedStake: "0" },
    },
  }, (params) => {
    if (isStakeEventRead(params)) {
      if (params.id) {
        if (tailFails) throw new Error("cirrus down");
        return [];
      }
      return [{ id: 1, event_name: "SelfBonded", block_timestamp: cirrusTime(now - 7 * 24 * 3600 + 60), attributes: { operator: paid, validator: paid, amount: units(1) } }];
    }
    return isRewardRead(params) ? sumRewards([{ validator: paid, amount: 7n * UNIT, time: now - 3600 }], params) : [];
  });

  const info = await service.getStratoStakingInfo("access-token");
  assert.deepEqual(info.validators.map((v) => v.estimatedApy), ["-", "-"]);
  assert.equal(info.estimatedApy, "-");
  assert.equal(await service.getStratoStakingNetworkApy("access-token"), null);

  // The failure is not kept for the snapshot: the next read retries, and a validator the
  // week paid nothing reads 0.00, not unknown.
  tailFails = false;
  const recovered = await service.getStratoStakingInfo("access-token");
  assert.equal(recovered.validators[0].estimatedApy, "10.00");
  assert.equal(recovered.validators[1].estimatedApy, "0.00");
  assert.ok(eventReads.filter((params) => isStakeEventRead(params) && params.id === "gt.1").length >= 2);
});

test("a seated record that was kicked still counts toward the emission and the proposer draw", async (t) => {
  // Kicked while the governance link was off: inactive, its self-bond released, still seated
  // with its delegated stake, as StratoStaking._kick leaves it.
  const [a, b, kicked] = ["a8", "b9", "c0"].map((c) => c.repeat(20));
  const { service } = await mockV2(t, "0".repeat(39) + "6", {
    maxCommissionBps: "2000",
    governanceSyncEnabled: false,
    // S0 equal to the set's 3000 of stake: 300 STRATO a year.
    emissionStartTime: "1",
    emissionRateE0: units(300),
    emissionStakeS0: units(3000),
    emissionReserveR0: units(1_000_000),
    emissionReserve: units(1_000_000),
    operators: {
      [a]: { exists: true, active: true, selfBond: units(1000), delegatedStake: "0" },
      [b]: { exists: true, active: true, commissionBps: "1000", selfBond: units(1000), delegatedStake: "0" },
      [kicked]: { exists: true, active: false, selfBond: "0", delegatedStake: units(1000) },
    },
    isValidator: { [a]: true, [b]: true, [kicked]: true },
  }, () => []);

  const info = await service.getStratoStakingInfo("access-token");
  // A third of 300 a year on 1000 each; leaving the kicked record out would show 12.24%.
  assert.deepEqual(info.validators.map((v) => v.expectedApy), ["10.00", "9.00", "0.00"]);
});

test("a busy week with distinct stakes everywhere is computed quickly", async (t) => {
  // 50 validators, each changing stake 47 times at its own times, so every validator has a
  // different stake in each of the 48 segments the week is cut into. Exact fractions summed
  // across these took minutes and blocked the event loop.
  const validators = Array.from({ length: 50 }, (_, v) => (v + 1).toString(16).padStart(40, "a"));
  const now = Math.floor(Date.now() / 1000);
  const since = now - 7 * 24 * 60 * 60;
  const stakeEvents: any[] = [];
  const rewards: Array<{ validator: string; amount: bigint; time: number }> = [];
  const operators: Record<string, any> = {};
  validators.forEach((validator, v) => {
    let stake = 1000n * UNIT + BigInt(v) * 7919n;
    for (let k = 0; k < 47; k++) {
      const amount = BigInt(v + 1) * UNIT + BigInt(k) * 104729n + 1n;
      stakeEvents.push({
        id: stakeEvents.length + 1,
        event_name: "Staked",
        block_timestamp: cirrusTime(since + 600 + k * 12600 + v * 7),
        attributes: { user: "e".repeat(40), validator, amount: amount.toString() },
      });
      stake += amount;
    }
    for (let k = 0; k < 48; k++) {
      rewards.push({ validator, amount: BigInt(v + 1) * 10n ** 15n + BigInt(k) * 31337n, time: since + 6300 + k * 12600 });
    }
    operators[validator] = { exists: true, active: true, selfBond: stake.toString(), delegatedStake: "0" };
  });

  const { service, eventReads } = await mockV2(t, "0".repeat(39) + "7", { operators }, (params) => {
    if (isStakeEventRead(params)) {
      const offset = Number(params.offset || 0);
      return params.id ? [] : stakeEvents.slice(offset, offset + Number(params.limit || stakeEvents.length));
    }
    return isRewardRead(params) ? sumRewards(rewards, params) : [];
  });

  // Warm the caches (the reads are mocked), then time the computation alone.
  await service.getStratoStakingInfo("access-token");
  // The 2350 change times snap to a 48-segment grid.
  assert.ok(eventReads.filter(isRewardRead).length <= 48);
  const started = performance.now();
  const info = await service.getStratoStakingInfo("access-token");
  const network = await service.getStratoStakingNetworkApy("access-token");
  const elapsed = performance.now() - started;
  assert.ok(elapsed < 500, `${elapsed.toFixed(0)} ms`);
  assert.ok(info.validators.every((v) => Number(v.estimatedApy) > 0));
  assert.equal(network, info.estimatedApy);
});
