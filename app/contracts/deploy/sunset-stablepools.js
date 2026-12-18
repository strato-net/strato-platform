/**
 * StablePool sunset: refund every LP, burn the LP supply, lock every pool and
 * leave the pool and LP token proxies with no logic and no owner.
 * Dry run by default; nothing is submitted without --execute.
 *
 * Phases, per pool, each idempotent and checked against Cirrus before the next
 * one starts (a re-run skips what is already in effect):
 *
 *   0. Preconditions. The pool proxy must already run the StablePool logic that
 *      has refundAllFor/finalizeSunset (deploy it with upgrade-stablepools.js
 *      first). The dry run lists the LP holders, the refund each would get and
 *      flags holders that are contracts.
 *   1. setPaused(true). A pool disabled before the sunset (e.g. drained by a
 *      merge) is re-enabled with setDisabled(false), which leaves it paused, so
 *      its remaining LP can be burned too.
 *   2. refundAllFor(batch) for deterministic batches of holders (LP > 0, sorted
 *      by balance desc then address, so every admin votes byte-identical args),
 *      re-listing holders from Cirrus until only the 0xdead lock remains. A
 *      failing batch is retried holder by holder and the failing holder reported.
 *   3. finalizeSunset(dustReceiver): residue (admin fees, the share behind the
 *      MINIMUM_LIQUIDITY lock, rounding dust) to the receiver; pool disabled.
 *   4. pause() on the LP token, then PoolFactory.removeStablePools([pool]) so
 *      the factory stops listing it (needs the factory upgraded with
 *      `upgrade-stablepools.js --with-factory`; skip with --skip-factory).
 *   5. IRREVERSIBLE, only with --renounce and only once 1-4 are in effect:
 *      setLogicContract(0) on the LP token and pool proxies, then, once both are
 *      confirmed, renounceOwnership() on both.
 *   6. Verification report.
 *
 * Governance: pools and LP tokens are owned by the AdminRegistry (0x100c). On a
 * network with several admins each call records a vote. The script waits a
 * bounded time for each effect, reports PENDING with the issue ids and exits 2;
 * have the other admins run the same command (or vote the same issues), then
 * RE-RUN it. Issue ids are kept in sunset-stablepools.state.<env>.json; an issue
 * that passed but sits in the registry timelock is executed by the first re-run
 * after its executableAt.
 *
 * Usage (from app/contracts):
 *   node deploy/sunset-stablepools.js --env testnet                       # dry run (no credentials needed)
 *   node deploy/sunset-stablepools.js --env testnet --execute             # phases 1-4
 *   node deploy/sunset-stablepools.js --env testnet --execute --renounce  # ...and phase 5
 *
 * Options:
 *   --env testnet|prod        Network (required). Picks the node and Cirrus URLs.
 *   --execute                 Submit transactions. Without it the plan is printed only.
 *   --renounce                Also run phase 5 (zero logic + renounce ownership). Irreversible.
 *   --pools a,b,c             Restrict to these pool proxies.
 *   --batch-size <n>          Holders per refundAllFor call (default 10).
 *   --dust-receiver <addr>    Receiver of the residue (default: the factory's feeCollector).
 *   --skip-factory            Do not unlist the pools from the PoolFactory.
 *   --poll-timeout <ms>       How long to wait for each on-chain effect (default 180000).
 *   --allow-no-pools          Accept "zero pools discovered" (otherwise an error).
 *   --env-file <path>         Credentials file (default app/contracts/.env).
 *
 * Credentials (only for --execute), from the env file:
 *   OAUTH_URL, OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET,
 *   GLOBAL_ADMIN_NAME, GLOBAL_ADMIN_PASSWORD (an AdminRegistry admin),
 *   OAUTH_TOTP (only if the account is OTP-gated).
 *   NODE_URL is set from --env; NODE_URL_OVERRIDE replaces it if you need a different node.
 *
 * Exit codes: 0 = done and verified (or dry run); 2 = pending governance votes; 1 = error.
 */
const path = require('path');
const crypto = require('crypto');
const fs = require('fs-extra');
const axios = require('axios');
const dotenv = require('dotenv');
const {
  PROFILES,
  normalizeAddr,
  isZeroAddr,
  makeCirrus,
  discover,
  issueIdFromReceipt,
  callContract,
  waitForEffect,
} = require('./upgrade-stablepools');

const DEAD = '000000000000000000000000000000000000dead';
const ZERO = '0000000000000000000000000000000000000000';
const EMPTY_CODE_HASH = 'c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470';
const MAX_REFUND_ROUNDS = 5;
const CIRRUS_ROW_LIMIT = 10000;

const short = (a) => `${a.slice(0, 8)}…${a.slice(-4)}`;
const isAddr = (a) => /^[0-9a-f]{40}$/.test(normalizeAddr(a));

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

function printUsage() {
  console.error('Usage: node deploy/sunset-stablepools.js --env testnet|prod [--execute] [--renounce]');
  console.error('       [--pools a,b,c] [--batch-size <n>] [--dust-receiver <addr>] [--skip-factory]');
  console.error('       [--poll-timeout <ms>] [--allow-no-pools] [--env-file <path>]');
}

function parseArgs() {
  const args = process.argv.slice(2);
  const parsed = { execute: false };
  const flags = new Set(['execute', 'dry-run', 'renounce', 'skip-factory', 'allow-no-pools']);
  for (let i = 0; i < args.length; i++) {
    if (!args[i].startsWith('--')) throw new Error(`Unexpected argument: ${args[i]}`);
    const key = args[i].slice(2);
    if (flags.has(key)) {
      parsed[key] = true;
      continue;
    }
    const value = args[i + 1];
    if (!value || value.startsWith('--')) throw new Error(`Missing value for argument: ${args[i]}`);
    parsed[key] = value;
    i++;
  }
  if (parsed['dry-run'] && parsed.execute) throw new Error('--dry-run and --execute are mutually exclusive');
  if (parsed.renounce && !parsed.execute) throw new Error('--renounce only makes sense with --execute');
  if (!parsed.env || !PROFILES[parsed.env]) throw new Error('--env must be testnet or prod');
  if (parsed['dust-receiver'] && (!isAddr(parsed['dust-receiver']) || isZeroAddr(parsed['dust-receiver']))) {
    throw new Error('--dust-receiver must be a non-zero 40-hex-digit address');
  }
  const batchSize = parseInt(parsed['batch-size'] || '10', 10);
  if (!(batchSize >= 1)) throw new Error('--batch-size must be a positive integer');
  parsed.batchSize = batchSize;
  return parsed;
}

// ---------------------------------------------------------------------------
// Cirrus reads (public; dry runs need no credentials)
// ---------------------------------------------------------------------------

const big = (v) => BigInt(v || '0');

function fmtUnits(value, decimals) {
  const d = BigInt(decimals);
  const base = 10n ** d;
  const whole = value / base;
  let frac = (value % base).toString().padStart(Number(d), '0').slice(0, 6).replace(/0+$/, '');
  return frac ? `${whole}.${frac}` : `${whole}`;
}

/** Holders of `token` with a positive balance, 0xdead excluded, in batch order. */
async function loadHolders(cirrus, token) {
  const rows = await cirrus('BlockApps-Token-_balances', {
    address: `eq.${token}`,
    select: 'key,value::text',
    limit: String(CIRRUS_ROW_LIMIT),
  });
  if (rows.length >= CIRRUS_ROW_LIMIT) {
    throw new Error(`LP token ${token} has ${rows.length}+ balance rows; page the holder list before running`);
  }
  let dead = 0n;
  const holders = [];
  for (const r of rows) {
    const address = normalizeAddr(r.key);
    const balance = big(r.value);
    if (address === DEAD) dead = balance;
    else if (balance > 0n) holders.push({ address, balance });
  }
  holders.sort((a, b) => (a.balance === b.balance ? (a.address < b.address ? -1 : 1) : (a.balance > b.balance ? -1 : 1)));
  return { holders, dead };
}

async function lpBalancesOf(cirrus, token, addresses) {
  const rows = await cirrus('BlockApps-Token-_balances', {
    address: `eq.${token}`,
    key: `in.(${addresses.join(',')})`,
    select: 'key,value::text',
  });
  return new Map(rows.map((r) => [normalizeAddr(r.key), big(r.value)]));
}

async function proxyRow(cirrus, address) {
  const rows = await cirrus('BlockApps-Proxy', { address: `eq.${address}`, select: 'logicContract,_owner' });
  return rows[0] ? { logic: normalizeAddr(rows[0].logicContract), owner: normalizeAddr(rows[0]._owner) } : null;
}

async function poolFlags(cirrus, pool) {
  const rows = await cirrus('BlockApps-StablePool', { address: `eq.${pool}`, select: 'isPaused,isDisabled' });
  return rows[0] || { isPaused: false, isDisabled: false };
}

async function hasSunsetEvent(cirrus, pool) {
  try {
    const rows = await cirrus('BlockApps-StablePool-Sunset', { address: `eq.${pool}`, select: 'dustReceiver', limit: '1' });
    return rows.length > 0;
  } catch (error) {
    // Cirrus creates an event table on the first emission: no table, no Sunset yet.
    if (error.response && error.response.status === 404) return false;
    throw error;
  }
}

async function lpPaused(cirrus, token) {
  const rows = await cirrus('BlockApps-Token', { address: `eq.${token}`, select: '_paused' });
  return !!(rows[0] && rows[0]._paused);
}

async function listedInFactory(cirrus, factory, pool) {
  const rows = await cirrus('BlockApps-PoolFactory-allPools', { address: `eq.${factory}`, value: `eq.${pool}`, select: 'key' });
  return rows.length > 0;
}

/** Everything the plan and the phase checks need for one pool. */
async function loadPool(cirrus, pool) {
  const address = pool.address;
  const lpToken = normalizeAddr(pool.lpToken);
  const [flagsRows, coinRows, ledgerRows, adminRows, lpRows, sunset, lpProxy] = await Promise.all([
    cirrus('BlockApps-StablePool', { address: `eq.${address}`, select: 'isPaused,isDisabled,poolContainsRebasingTokens' }),
    cirrus('BlockApps-StablePool-coins', { address: `eq.${address}`, select: 'key,value' }),
    cirrus('BlockApps-StablePool-tokenBalances', { address: `eq.${address}`, select: 'key,value::text' }),
    cirrus('BlockApps-StablePool-adminBalances', { address: `eq.${address}`, select: 'key,value::text' }),
    cirrus('BlockApps-Token', { address: `eq.${lpToken}`, select: '_symbol,_totalSupply::text,_paused' }),
    hasSunsetEvent(cirrus, address),
    proxyRow(cirrus, lpToken),
  ]);
  const flags = flagsRows[0] || {};
  const coins = coinRows
    .map((r) => ({ index: Number(r.key), address: normalizeAddr(r.value) }))
    .filter((c) => !isZeroAddr(c.address))
    .sort((a, b) => a.index - b.index);
  const coinAddrs = coins.map((c) => c.address);
  const [metaRows, heldRows] = coinAddrs.length === 0 ? [[], []] : await Promise.all([
    cirrus('BlockApps-Token', { address: `in.(${coinAddrs.join(',')})`, select: 'address,_symbol,customDecimals' }),
    cirrus('BlockApps-Token-_balances', { address: `in.(${coinAddrs.join(',')})`, key: `eq.${address}`, select: 'address,value::text' }),
  ]);
  const meta = new Map(metaRows.map((r) => [normalizeAddr(r.address), r]));
  const held = new Map(heldRows.map((r) => [normalizeAddr(r.address), big(r.value)]));
  const ledger = new Map(ledgerRows.map((r) => [normalizeAddr(r.key), big(r.value)]));
  const admin = new Map(adminRows.map((r) => [normalizeAddr(r.key), big(r.value)]));
  const rebasing = !!flags.poolContainsRebasingTokens;
  for (const c of coins) {
    const m = meta.get(c.address) || {};
    c.symbol = m._symbol || short(c.address);
    c.decimals = Number(m.customDecimals || 18);
    c.held = held.get(c.address) || 0n;
    c.admin = admin.get(c.address) || 0n;
    // What the pool's _balances() reports: the reserve owed to LPs.
    const gross = rebasing ? c.held : (ledger.get(c.address) || 0n);
    c.reserve = gross > c.admin ? gross - c.admin : 0n;
  }
  const lpRow = lpRows[0] || {};
  const { holders, dead } = await loadHolders(cirrus, lpToken);
  const lpSupply = big(lpRow._totalSupply);
  const isDisabled = !!flags.isDisabled;
  return {
    ...pool,
    lpToken,
    isPaused: !!flags.isPaused,
    isDisabled,
    rebasing,
    coins,
    lpSymbol: lpRow._symbol || 'LP',
    lpSupply,
    lpPaused: !!lpRow._paused,
    lpProxy,
    holders,
    dead,
    sunset,
    // Finalized by this script, or disabled with nothing left to refund (no LP
    // beyond the lock, no coins): either way phases 1-3 have nothing to do.
    settled: isDisabled && (sunset || (lpSupply === dead && coins.every((c) => c.held === 0n))),
    poolDead: !!pool.proxy && isZeroAddr(pool.proxy.logic),
  };
}

/** refundAllFor's arithmetic, applied in batch order, on the Cirrus snapshot. */
function previewRefunds(p) {
  const reserves = p.coins.map((c) => c.reserve);
  let supply = p.lpSupply;
  return p.holders.map((h) => {
    const amounts = reserves.map((r) => (supply > 0n ? (r * h.balance) / supply : 0n));
    amounts.forEach((a, i) => { reserves[i] -= a; });
    supply -= h.balance;
    return { ...h, amounts };
  });
}

/**
 * { kind: 'contract' | 'account' | 'unknown', name } from the public account
 * endpoint: accounts carry the empty code hash and no contract name.
 */
async function accountKind(profile, address) {
  try {
    const { data } = await axios.get(`${profile.cirrusUrl}/strato-api/eth/v1.2/account`, { params: { address } });
    const row = Array.isArray(data) ? data[0] : data;
    if (!row) return { kind: 'account', name: null };
    const ch = row.codeHash && typeof row.codeHash === 'object' ? row.codeHash.digest : row.codeHash;
    const digest = normalizeAddr(ch || '');
    const isContract = !!row.contractName || (!!digest && digest !== EMPTY_CODE_HASH);
    return { kind: isContract ? 'contract' : 'account', name: row.contractName || null };
  } catch (error) {
    return { kind: 'unknown', name: null };
  }
}

/** Whether the contract at `address` exposes `fns` (bloc details), or null if it cannot be read. */
async function hasFunctions(nodeUrl, tokenObj, address, fns) {
  try {
    const headers = tokenObj ? { Authorization: `Bearer ${tokenObj.token}` } : {};
    const { data } = await axios.get(`${nodeUrl}/bloc/v2.2/contracts/contract/${address}/details`, { headers });
    const functions = (data && data._functions) || {};
    return fns.every((f) => !!functions[f]);
  } catch (error) {
    return null;
  }
}

function toBatches(holders, batchSize) {
  const batches = [];
  for (let i = 0; i < holders.length; i += batchSize) {
    batches.push(holders.slice(i, i + batchSize).map((h) => h.address));
  }
  return batches;
}

// ---------------------------------------------------------------------------
// Plan
// ---------------------------------------------------------------------------

function poolStage(p) {
  if (p.poolDead) return p.proxy.owner && !isZeroAddr(p.proxy.owner) ? 'logic removed, owner not yet renounced' : 'sunset complete';
  if (p.settled) return p.sunset ? 'finalized' : 'disabled with nothing left to refund (phases 1-3 skipped)';
  if (p.isDisabled) return 'disabled before the sunset (will be re-enabled while paused to burn its LP)';
  if (p.isPaused) return p.holders.length ? 'paused, refunds outstanding' : 'paused, ready to finalize';
  return 'live';
}

async function printPlan(ctx, pools, dustReceiver) {
  console.log(`Network:            ${ctx.env}`);
  console.log(`Dust receiver:      ${dustReceiver || '!! none (factory feeCollector unknown; pass --dust-receiver)'}`);
  console.log(`Pools discovered:   ${pools.length}\n`);
  for (const p of pools) {
    console.log(`Pool ${p.address}  [${poolStage(p)}]`);
    console.log(`  proxy logic ${p.proxy ? p.proxy.logic || '?' : '!! NOT A PROXY'}  owner ${p.proxy ? p.proxy.owner : '?'}`);
    if (p.poolDead) continue;
    if (p.sunsetLogic === false) console.log('  !! logic has no refundAllFor/finalizeSunset: run upgrade-stablepools.js first');
    else if (p.sunsetLogic === null) console.log('  logic sunset-capable: not checked (needs credentials; checked again at --execute)');
    console.log(`  coins: ${p.coins.map((c) => `${c.symbol} reserve ${fmtUnits(c.reserve, c.decimals)} (held ${fmtUnits(c.held, c.decimals)}, admin fees ${fmtUnits(c.admin, c.decimals)})`).join('; ')}${p.rebasing ? '  [rebasing]' : ''}`);
    console.log(`  LP ${p.lpToken} (${p.lpSymbol})  supply ${fmtUnits(p.lpSupply, 18)}  locked at 0xdead ${p.dead}  ${p.lpPaused ? 'paused' : 'not paused'}`);
    console.log(`  LP proxy logic ${p.lpProxy ? p.lpProxy.logic : '!! NOT A PROXY'}  owner ${p.lpProxy ? p.lpProxy.owner : '?'}`);
    const preview = previewRefunds(p);
    const held = p.holders.reduce((s, h) => s + h.balance, 0n);
    if (held + p.dead !== p.lpSupply) console.log('  WARNING: holder balances + 0xdead do not sum to the LP supply; Cirrus may be lagging');
    console.log(`  ${preview.length} holder(s) to refund in ${Math.ceil(preview.length / ctx.batchSize)} batch(es) of up to ${ctx.batchSize}:`);
    for (const h of preview) {
      const { kind, name } = await accountKind(ctx.profile, h.address);
      const flag = kind === 'contract'
        ? `  !! CONTRACT holder (${name || 'unknown contract'}): confirm it can receive and move the coins`
        : (kind === 'unknown' ? '  (account type unknown)' : '');
      const amounts = h.amounts.map((a, i) => `${fmtUnits(a, p.coins[i].decimals)} ${p.coins[i].symbol}`).join(', ');
      console.log(`    ${h.address}  LP ${fmtUnits(h.balance, 18)}  -> ${amounts}${flag}`);
    }
  }
  console.log('');
}

// ---------------------------------------------------------------------------
// State file: in-flight vote issues survive re-runs
// ---------------------------------------------------------------------------

function stateFilePath(env) {
  return path.join(__dirname, `sunset-stablepools.state.${env}.json`);
}

function loadState(env, nodeUrl) {
  const file = stateFilePath(env);
  if (!fs.existsSync(file)) return { issues: {} };
  const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
  if (parsed.nodeUrl && parsed.nodeUrl !== nodeUrl) {
    throw new Error(`State file ${file} was written for a different node (${parsed.nodeUrl}); delete it or fix the node before re-running.`);
  }
  return { issues: {}, ...parsed };
}

function saveState(ctx) {
  fs.writeFileSync(stateFilePath(ctx.env), JSON.stringify({ ...ctx.state, nodeUrl: ctx.chain.nodeUrl }, null, 2));
}

// ---------------------------------------------------------------------------
// Governed calls (only reachable with --execute)
// ---------------------------------------------------------------------------

async function queuedIssue(cirrus, issueId) {
  const rows = await cirrus('BlockApps-AdminRegistry-IssueQueued', {
    issueId: `eq.${issueId}`,
    select: 'executableAt,expiresAt',
    order: 'block_timestamp.desc',
    limit: '1',
  });
  return rows[0] ? { executableAt: Number(rows[0].executableAt), expiresAt: Number(rows[0].expiresAt) } : null;
}

/**
 * Vote (or, for an account-owned proxy, call) `callArgs` unless `isDone()`
 * already holds; execute it instead if it passed and sits in the timelock.
 * Returns 'done' or 'pending'; throws if the transaction itself fails.
 */
async function governed(ctx, key, label, callArgs, isDone) {
  if (await isDone()) {
    console.log(`  ${label}: already in effect.`);
    return 'done';
  }
  const util = require('./util');
  const routed = await util.proxyOwnerCallArgs(ctx.chain.tokenObj, callArgs, ctx.chain.nodeUrl);
  const viaRegistry = routed.method === 'castVoteOnIssue';
  const recorded = ctx.state.issues[key];

  if (viaRegistry && recorded && recorded.issueId) {
    const queued = await queuedIssue(ctx.cirrus, recorded.issueId);
    const now = Math.floor(Date.now() / 1000);
    if (queued && now < queued.executableAt) {
      ctx.pending.push(`${label} — issue ${recorded.issueId} passed; timelocked until ${new Date(queued.executableAt * 1000).toISOString()}, re-run after that`);
      return 'pending';
    }
    if (queued && now <= queued.expiresAt) {
      console.log(`  ${label}: executing queued issue ${recorded.issueId}`);
      await callContract(ctx.chain, routed.contract, 'executeIssue', routed.args);
      return settle(ctx, key, label, isDone, recorded.issueId);
    }
  }

  let receipt;
  try {
    receipt = await callContract(ctx.chain, routed.contract, routed.method, routed.args);
  } catch (error) {
    if (/queued issue/i.test(error.message)) {
      ctx.pending.push(`${label} — its issue is queued in the registry timelock; re-run once it is executable`);
      return 'pending';
    }
    throw error;
  }
  const issueId = viaRegistry ? issueIdFromReceipt(receipt) : null;
  if (issueId) {
    ctx.state.issues[key] = { issueId, label };
    saveState(ctx);
    console.log(`  ${label}: vote recorded on issue ${issueId}`);
  }
  return settle(ctx, key, label, isDone, issueId);
}

async function settle(ctx, key, label, isDone, issueId) {
  const result = await waitForEffect(isDone, ctx.pollTimeoutMs, label);
  if (result === 'pending') {
    ctx.pending.push(`${label}${issueId ? ` — vote on issue ${issueId}` : ''}`);
  } else {
    console.log(`  ${label}: done.`);
    if (ctx.state.issues[key]) {
      delete ctx.state.issues[key];
      saveState(ctx);
    }
  }
  return result;
}

const poolCall = (pool, method, args) => ({ contract: { address: pool, name: 'StablePool' }, method, args });

// ---------------------------------------------------------------------------
// Phases
// ---------------------------------------------------------------------------

async function phasePause(ctx, p) {
  const label = `pool ${short(p.address)}`;
  if (p.isDisabled && !p.settled) {
    // setDisabled(false) keeps isPaused = true (setDisabled(true) set it).
    const r = await governed(ctx, `enable:${p.address}`, `${label} re-enable (stays paused)`,
      poolCall(p.address, 'setDisabled', { _isDisabled: false }),
      async () => !(await poolFlags(ctx.cirrus, p.address)).isDisabled);
    if (r !== 'done') return r;
  }
  return governed(ctx, `pause:${p.address}`, `${label} setPaused(true)`,
    poolCall(p.address, 'setPaused', { _isPaused: true }),
    async () => {
      const f = await poolFlags(ctx.cirrus, p.address);
      return !!f.isPaused && !f.isDisabled;
    });
}

async function refundBatch(ctx, p, batch) {
  const key = `refund:${p.address}:${crypto.createHash('sha256').update(batch.join(',')).digest('hex').slice(0, 16)}`;
  const label = `pool ${short(p.address)} refundAllFor(${batch.length === 1 ? batch[0] : `${batch.length} holders`})`;
  try {
    return await governed(ctx, key, label, poolCall(p.address, 'refundAllFor', { holders: batch }), async () => {
      const balances = await lpBalancesOf(ctx.cirrus, p.lpToken, batch);
      return batch.every((h) => (balances.get(h) || 0n) === 0n);
    });
  } catch (error) {
    if (batch.length === 1) {
      ctx.failures.push(`refund of ${batch[0]} on pool ${p.address} failed: ${error.message}`);
      return 'failed';
    }
    console.log(`  ${label} failed (${error.message}); retrying holder by holder`);
    let result = 'done';
    for (const holder of batch) {
      const r = await refundBatch(ctx, p, [holder]);
      if (r === 'failed') result = 'failed';
      else if (r === 'pending' && result === 'done') result = 'pending';
    }
    return result;
  }
}

async function phaseRefund(ctx, p) {
  for (let round = 1; round <= MAX_REFUND_ROUNDS; round++) {
    const { holders } = await loadHolders(ctx.cirrus, p.lpToken);
    if (holders.length === 0) {
      console.log(`  pool ${short(p.address)}: no LP holder left besides the 0xdead lock.`);
      return 'done';
    }
    const batches = toBatches(holders, ctx.batchSize);
    console.log(`  pool ${short(p.address)}: round ${round}, ${holders.length} holder(s) in ${batches.length} batch(es)`);
    let result = 'done';
    for (const batch of batches) {
      const r = await refundBatch(ctx, p, batch);
      if (r === 'failed') result = 'failed';
      else if (r === 'pending' && result === 'done') result = 'pending';
    }
    if (result !== 'done') return result;
  }
  ctx.failures.push(`pool ${p.address}: LP holders still listed after ${MAX_REFUND_ROUNDS} refund rounds (Cirrus lag or LP moving between holders); re-run`);
  return 'failed';
}

async function phaseFinalize(ctx, p, dustReceiver) {
  return governed(ctx, `finalize:${p.address}`, `pool ${short(p.address)} finalizeSunset(${dustReceiver})`,
    poolCall(p.address, 'finalizeSunset', { dustReceiver }),
    async () => (await loadPool(ctx.cirrus, p)).settled);
}

async function phaseLpPause(ctx, p) {
  return governed(ctx, `lppause:${p.lpToken}`, `LP ${short(p.lpToken)} pause()`,
    { contract: { address: p.lpToken, name: 'Token' }, method: 'pause', args: {} },
    async () => lpPaused(ctx.cirrus, p.lpToken));
}

async function phaseUnlist(ctx, p, factory) {
  const label = `factory removeStablePools([${short(p.address)}])`;
  try {
    return await governed(ctx, `unlist:${p.address}`, label,
      { contract: { address: factory, name: 'PoolFactory' }, method: 'removeStablePools', args: { poolAddresses: [p.address] } },
      async () => !(await listedInFactory(ctx.cirrus, factory, p.address)));
  } catch (error) {
    if (/removeStablePools not found/.test(error.message)) {
      ctx.failures.push(`factory ${factory} has no removeStablePools: run upgrade-stablepools.js --with-factory first, or pass --skip-factory`);
      return 'failed';
    }
    throw error;
  }
}

async function phaseProxies(ctx, p) {
  // Last look before the irreversible step: the pool must be settled with no
  // LP holder left and its LP token paused, whatever earlier phases reported.
  const pp = await proxyRow(ctx.cirrus, p.address);
  if (!pp || !isZeroAddr(pp.logic)) {
    const fresh = await loadPool(ctx.cirrus, p);
    if (!fresh.settled || fresh.holders.length > 0 || fresh.lpSupply !== fresh.dead || !fresh.lpPaused) {
      ctx.failures.push(`pool ${p.address}: not settled (refunds, finalize or LP pause not in effect in Cirrus); phase 5 refused`);
      return 'failed';
    }
  }
  const targets = [{ address: p.lpToken, what: 'LP proxy' }, { address: p.address, what: 'pool proxy' }];
  for (const t of targets) {
    const r = await governed(ctx, `nologic:${t.address}`, `${t.what} ${short(t.address)} setLogicContract(0)`,
      { contract: { address: t.address, name: 'Proxy' }, method: 'setLogicContract', args: { _logicContract: ZERO } },
      async () => { const row = await proxyRow(ctx.cirrus, t.address); return !!row && isZeroAddr(row.logic); });
    if (r !== 'done') return r;
  }
  // Only now: renouncing first would make the logic removal impossible.
  for (const t of targets) {
    const r = await governed(ctx, `renounce:${t.address}`, `${t.what} ${short(t.address)} renounceOwnership()`,
      { contract: { address: t.address, name: 'Proxy' }, method: 'renounceOwnership', args: {} },
      async () => { const row = await proxyRow(ctx.cirrus, t.address); return !!row && isZeroAddr(row.owner); });
    if (r !== 'done') return r;
  }
  return 'done';
}

// ---------------------------------------------------------------------------
// Verification
// ---------------------------------------------------------------------------

async function verify(ctx, pools, factory, renounce, skipFactory) {
  let complete = true;
  for (const pool of pools) {
    const p = await loadPool(ctx.cirrus, pool);
    const pp = await proxyRow(ctx.cirrus, p.address);
    const checks = [
      ['paused and disabled', p.isDisabled && p.isPaused],
      ['LP supply == 0xdead lock', p.lpSupply === p.dead],
      ['pool holds no coins', p.coins.every((c) => c.held === 0n)],
      ['LP token paused', p.lpPaused],
    ];
    if (!skipFactory && factory) checks.push(['unlisted from the factory', !(await listedInFactory(ctx.cirrus, factory, p.address))]);
    if (renounce) {
      checks.push(['pool proxy: no logic, no owner', !!pp && isZeroAddr(pp.logic) && isZeroAddr(pp.owner)]);
      checks.push(['LP proxy: no logic, no owner', !!p.lpProxy && isZeroAddr(p.lpProxy.logic) && isZeroAddr(p.lpProxy.owner)]);
    }
    console.log(`  ${p.address}`);
    for (const [name, ok] of checks) {
      console.log(`    ${ok ? 'ok ' : '-- '} ${name}`);
      if (!ok) complete = false;
    }
  }
  return complete;
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

async function main() {
  let args;
  try {
    args = parseArgs();
  } catch (error) {
    console.error(`Error parsing arguments: ${error.message}\n`);
    printUsage();
    process.exit(1);
  }
  const env = args.env;
  const profile = PROFILES[env];
  const execute = !!args.execute;
  const renounce = !!args.renounce;
  const skipFactory = !!args['skip-factory'];
  const pollTimeoutMs = parseInt(args['poll-timeout'] || '180000', 10);
  const restrictTo = args.pools ? args.pools.split(',').map((s) => s.trim()).filter(Boolean) : null;
  const cirrus = makeCirrus(profile);
  const ctx = { env, profile, cirrus, batchSize: args.batchSize, pollTimeoutMs, pending: [], failures: [], state: { issues: {} } };

  console.log(`StablePool sunset — ${execute ? `EXECUTE${renounce ? ' (with --renounce)' : ''}` : 'DRY RUN'} on ${env}`);
  console.log('=====================================================\n');

  // -------- Discovery (public Cirrus; works without credentials) --------
  console.log(`Discovering pools via ${profile.cirrusUrl}/cirrus/search/BlockApps-StablePool?DMaTime=gt.0 ...`);
  const { pools: found, factory, factories } = await discover(cirrus, restrictTo);
  if (factories.length > 1) {
    throw new Error(`Pools report more than one factory (${factories.join(', ')}); refusing to guess. Use --pools to split the run.`);
  }
  if (found.length === 0 && !args['allow-no-pools']) {
    throw new Error('No initialised StablePools found. If the network genuinely has none, re-run with --allow-no-pools.');
  }
  const refused = found.filter((p) => !p.proxy || (!p.logicIsStablePool && !isZeroAddr(p.proxy.logic)));
  const pools = [];
  for (const p of found.filter((x) => !refused.includes(x))) pools.push(await loadPool(cirrus, p));

  let dustReceiver = args['dust-receiver'] ? normalizeAddr(args['dust-receiver']) : null;
  if (!dustReceiver && factory) {
    const rows = await cirrus('BlockApps-PoolFactory', { address: `eq.${factory.address}`, select: 'feeCollector' });
    dustReceiver = rows[0] && !isZeroAddr(rows[0].feeCollector) ? normalizeAddr(rows[0].feeCollector) : null;
  }

  // -------- Credentials and chain access (only with --execute) --------
  if (execute) {
    const envFile = args['env-file'] ? path.resolve(args['env-file']) : path.resolve(__dirname, '../.env');
    if (!fs.existsSync(envFile)) throw new Error(`Credentials file not found: ${envFile}`);
    dotenv.config({ path: envFile });
    process.env.NODE_URL = process.env.NODE_URL_OVERRIDE || profile.nodeUrl;
    const requiredVars = ['GLOBAL_ADMIN_NAME', 'GLOBAL_ADMIN_PASSWORD', 'OAUTH_CLIENT_SECRET', 'OAUTH_CLIENT_ID', 'OAUTH_URL'];
    const missingVars = requiredVars.filter((v) => !process.env[v]);
    if (missingVars.length > 0) throw new Error(`Missing required environment variables in ${envFile}: ${missingVars.join(', ')}`);
    // config.js reads NODE_URL at load time, so require it only after setting it.
    const config = require('./config');
    const auth = require('./auth');
    const { rest, importer, util } = require('./strato');
    console.log(`Node:               ${config.nodes[0].url}`);
    console.log(`Authenticating as ${process.env.GLOBAL_ADMIN_NAME}...`);
    const token = await auth.getUserToken(process.env.GLOBAL_ADMIN_NAME, process.env.GLOBAL_ADMIN_PASSWORD);
    ctx.chain = { rest, importer, util, config, tokenObj: { token }, nodeUrl: config.nodes[0].url };
    ctx.state = loadState(env, ctx.chain.nodeUrl);
    console.log('Authenticated.\n');
  }

  for (const p of pools) {
    p.sunsetLogic = p.poolDead || p.settled ? true
      : await hasFunctions(ctx.chain ? ctx.chain.nodeUrl : profile.nodeUrl, ctx.chain ? ctx.chain.tokenObj : null, p.address, ['refundAllFor', 'finalizeSunset']);
  }

  await printPlan(ctx, pools, dustReceiver);
  if (refused.length > 0) {
    console.log(`Refusing ${refused.length} address(es) whose proxy/logic could not be confirmed as a StablePool:`);
    refused.forEach((p) => console.log(`  - ${p.address}  logic ${p.logic || '?'} (${p.logicType})`));
    console.log('Usually Cirrus lag; wait and re-run, or exclude them with --pools.\n');
  }
  if (!skipFactory && !factory) {
    console.log('Note: no single PoolFactory proxy found for these pools; the unlisting step is skipped.\n');
  }

  if (!execute) {
    console.log('Dry run only. Re-run with --execute to submit phases 1-4, and add --renounce for the irreversible phase 5.');
    return;
  }
  if (!dustReceiver) throw new Error('No dust receiver: the factory feeCollector is unknown; pass --dust-receiver <addr>.');

  // -------- Phases (phase-major, so pending votes for all pools land together) --------
  const live = pools.filter((p) => !p.poolDead);
  const blocked = new Set();
  for (const p of live) {
    if (p.sunsetLogic !== true) {
      ctx.failures.push(`pool ${p.address}: its logic has no refundAllFor/finalizeSunset${p.sunsetLogic === null ? ' (or could not be read)' : ''}; run upgrade-stablepools.js first`);
      blocked.add(p.address);
    }
  }
  const step = async (title, eligible, fn) => {
    console.log(title);
    for (const p of live) {
      if (blocked.has(p.address) || !eligible(p)) continue;
      const r = await fn(p);
      if (r !== 'done') blocked.add(p.address);
    }
    console.log('');
  };

  await step('Phase 1: pause', (p) => !p.settled, (p) => phasePause(ctx, p));
  await step('Phase 2: refund every LP holder', (p) => !p.settled, (p) => phaseRefund(ctx, p));
  await step('Phase 3: finalize', () => true, (p) => phaseFinalize(ctx, p, dustReceiver));
  await step('Phase 4: pause the LP tokens', () => true, (p) => phaseLpPause(ctx, p));
  if (!skipFactory && factory) {
    await step('Phase 4b: unlist from the PoolFactory', () => true, (p) => phaseUnlist(ctx, p, factory.address));
  }
  if (renounce) {
    // Pools whose logic is already gone only have the renounce left.
    for (const p of pools.filter((x) => x.poolDead)) live.push(p);
    await step('Phase 5: remove logic and renounce ownership (irreversible)', () => true, (p) => phaseProxies(ctx, p));
  } else {
    console.log('Phase 5 (setLogicContract(0) + renounceOwnership) not requested; re-run with --renounce once phases 1-4 are done.\n');
  }

  // -------- Verification --------
  console.log('Phase 6: verification');
  const complete = await verify(ctx, pools, skipFactory || !factory ? null : factory.address, renounce, skipFactory);

  console.log('\n====== Summary ======');
  console.log(`Network:        ${env}`);
  console.log(`Pools:          ${pools.length}${refused.length ? ` (+${refused.length} refused)` : ''}`);
  console.log(`Dust receiver:  ${dustReceiver}`);
  if (ctx.failures.length > 0) {
    console.log('\nFAILURES:');
    ctx.failures.forEach((f) => console.log(`  - ${f}`));
  }
  if (ctx.pending.length > 0) {
    console.log('\nPENDING GOVERNANCE VOTES (have the other admins vote, then RE-RUN this script):');
    ctx.pending.forEach((p) => console.log(`  - ${p}`));
  }
  console.log('=====================');
  if (ctx.failures.length > 0) process.exit(1);
  if (ctx.pending.length > 0) process.exit(2);
  if (!complete || refused.length > 0) {
    console.log('\nNot every check passed yet (see verification); re-run once Cirrus has caught up.');
    process.exit(1);
  }
  console.log(renounce ? '\nSunset complete.' : '\nPhases 1-4 complete; re-run with --renounce for phase 5.');
}

if (require.main === module) {
  main().catch((error) => {
    console.error('\nSunset failed:', error.message);
    if (process.env.DEBUG && error.stack) console.error(error.stack);
    process.exit(1);
  });
}

module.exports = main;
