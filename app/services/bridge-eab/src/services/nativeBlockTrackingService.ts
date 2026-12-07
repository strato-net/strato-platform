import { promises as fs } from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { NativeQuarantinedLog, NativeRedemptionHealth, NativeScanCheckpoint } from "../types";
import { HEALTH_POLL_TIMEOUT_MS } from "../config";

const quarantineEvidence = (entry: NativeQuarantinedLog) => JSON.stringify({
  id: entry.id, block: entry.block, firstSeenAt: entry.firstSeenAt,
  reason: entry.reason, log: entry.log,
});

const mergeQuarantines = (
  current: NativeQuarantinedLog[] = [],
  incoming: NativeQuarantinedLog[] = [],
): NativeQuarantinedLog[] => {
  const merged = new Map(current.map(entry => [entry.id, entry]));
  for (const entry of incoming) {
    const saved = merged.get(entry.id);
    if (!saved) { merged.set(entry.id, entry); continue; }
    if (quarantineEvidence(saved) !== quarantineEvidence(entry)) {
      throw new Error(`Conflicting native quarantine evidence: ${entry.id}`);
    }
    const history = new Map(saved.history.map(status => [status.id, status]));
    for (const status of entry.history) {
      const previous = history.get(status.id);
      if (previous && JSON.stringify(previous) !== JSON.stringify(status)) {
        throw new Error(`Conflicting native quarantine history: ${entry.id}`);
      }
      history.set(status.id, status);
    }
    merged.set(entry.id, {
      ...saved,
      history: [...history.values()].sort((a, b) => a.at - b.at || a.id.localeCompare(b.id)),
    });
  }
  return [...merged.values()].sort((a, b) => a.block - b.block || a.id.localeCompare(b.id));
};

export class NativeBlockTrackingService {
  private queue: Promise<unknown> = Promise.resolve();
  constructor(private readonly file = path.join(process.cwd(), "data", "nativeLastProcessedBlocks.json")) {}

  private async persist(data: Record<string, NativeScanCheckpoint>): Promise<void> {
    await fs.mkdir(path.dirname(this.file), { recursive: true });
    const temp = `${this.file}.${randomUUID()}.tmp`;
    try {
      const file = await fs.open(temp, "wx", 0o600);
      try { await file.writeFile(JSON.stringify(data)); await file.sync(); } finally { await file.close(); }
      await fs.rename(temp, this.file);
      const dir = await fs.open(path.dirname(this.file), "r");
      try { await dir.sync(); } finally { await dir.close(); }
    } finally { await fs.unlink(temp).catch(e => { if (e.code !== "ENOENT") throw e; }); }
  }

  private async load(): Promise<Record<string, NativeScanCheckpoint>> {
    let raw: Record<string, number | NativeScanCheckpoint>;
    try { raw = JSON.parse(await fs.readFile(this.file, "utf8")); }
    catch (error: any) { if (error.code === "ENOENT") return {}; throw error; }
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new Error("Invalid native scan journal");
    const result: Record<string, NativeScanCheckpoint> = {};
    for (const [chain, value] of Object.entries(raw)) {
      const state = typeof value === "number" ? { block: value, reconciliationBlock: 0 } : value;
      if (!/^\d+$/.test(chain) || !state || ![state.block, state.reconciliationBlock].every(n => Number.isSafeInteger(n) && n >= 0) ||
          (state.hash !== undefined && !/^0x[0-9a-f]{64}$/i.test(state.hash)) ||
          (state.bridge !== undefined && !/^0x[0-9a-f]{40}$/i.test(state.bridge))) throw new Error("Invalid native scan journal");
      if ([state.lastObservedOnchainBlock, state.lastOnchainCursorUpdatedAt,
        state.confirmedHead, state.forwardProgressAt, state.auditProgressAt]
          .some(value => value !== undefined && (!Number.isSafeInteger(value) || value < 0))) throw new Error("Invalid native scan progress");
      if (state.pendingRedemptions !== undefined) {
        if (!Array.isArray(state.pendingRedemptions)) throw new Error("Invalid native pending redemptions");
        const identities = new Set<string>();
        for (const pending of state.pendingRedemptions) {
          const deposit = pending?.deposit;
          const identity = `${deposit?.externalBridge?.toLowerCase()}:${deposit?.externalRedemptionId}`;
          if (!pending || !Number.isSafeInteger(pending.block) || pending.block < 0 ||
              (pending.observedAt !== undefined && (!Number.isSafeInteger(pending.observedAt) || pending.observedAt < 0)) ||
              !/^0x[0-9a-f]{64}$/i.test(pending.blockHash || "") || !deposit ||
              String(deposit.externalChainId) !== chain ||
              ![deposit.externalBridge, deposit.externalSender, deposit.representationToken, deposit.stratoRecipient]
                .every(value => /^0x[0-9a-f]{40}$/i.test(value || "")) ||
              !/^0x[0-9a-f]{64}$/i.test(deposit.externalTxHash || "") ||
              !/^\d+$/.test(String(deposit.externalRedemptionId)) || BigInt(deposit.externalRedemptionId) <= 0n ||
              !/^\d+$/.test(deposit.stratoTokenAmount) || BigInt(deposit.stratoTokenAmount) <= 0n ||
              (deposit.actionToken !== undefined && !/^0x[0-9a-f]{40}$/i.test(deposit.actionToken)) ||
              (deposit.minFinalOut !== undefined && !/^\d+$/.test(deposit.minFinalOut)) ||
              (deposit.actionToken && !/^0x0{40}$/i.test(deposit.actionToken) && BigInt(deposit.minFinalOut || "0") <= 0n) ||
              identities.has(identity)) throw new Error("Invalid native pending redemption");
          identities.add(identity);
        }
      }
      if (state.quarantinedLogs !== undefined) {
        if (!Array.isArray(state.quarantinedLogs)) throw new Error("Invalid native quarantined logs");
        const identities = new Set<string>();
        for (const entry of state.quarantinedLogs) {
          const log = entry?.log;
          const expectedId = log && /^0x[0-9a-f]{64}$/i.test(log.transactionHash || "") &&
            /^0x[0-9a-f]+$/i.test(log.logIndex || "")
            ? `${log.transactionHash.toLowerCase().slice(2)}:${BigInt(log.logIndex).toString()}`
            : "";
          if (!entry || entry.id !== expectedId || identities.has(entry.id) ||
              !Number.isSafeInteger(entry.block) || entry.block < 0 ||
              !Number.isSafeInteger(entry.firstSeenAt) || entry.firstSeenAt < 0 ||
              typeof entry.reason !== "string" || !entry.reason.length || entry.reason.length > 512 ||
              !log || !/^0x[0-9a-f]{40}$/i.test(log.address || "") ||
              !/^0x[0-9a-f]{64}$/i.test(log.blockHash || "") ||
              !/^0x[0-9a-f]+$/i.test(log.blockNumber || "") || Number(BigInt(log.blockNumber)) !== entry.block ||
              !/^0x[0-9a-f]{64}$/i.test(log.transactionHash || "") ||
              !/^0x[0-9a-f]+$/i.test(log.logIndex || "") ||
              !Array.isArray(log.topics) || !log.topics.length ||
              log.topics.some(topic => !/^0x[0-9a-f]*$/i.test(topic)) ||
              !/^0x[0-9a-f]*$/i.test(log.data || "") ||
              !Array.isArray(entry.history) || !entry.history.length ||
              entry.history[0].status !== "quarantined" ||
              entry.history[0].reason !== entry.reason ||
              entry.history.filter(status => status.status === "quarantined").length !== 1 ||
              entry.history.filter(status => status.status === "reconciled").length > 1 ||
              entry.history.filter(status => status.status === "replayed").length > 1 ||
              entry.history.some((status, index) => index > 0 && status.at < entry.history[index - 1].at)) {
            throw new Error("Invalid native quarantined log");
          }
          const statuses = new Set<string>();
          for (const status of entry.history) {
            if (!status || typeof status.id !== "string" || !status.id.length || status.id.length > 128 ||
                statuses.has(status.id) || !Number.isSafeInteger(status.at) || status.at < 0 ||
                !["quarantined", "reconciled", "replayed"].includes(status.status) ||
                (status.status !== "replayed" &&
                  (typeof status.reason !== "string" || !status.reason.length || status.reason.length > 512)) ||
                (status.status === "reconciled" &&
                  (typeof status.actor !== "string" || !status.actor.length || status.actor.length > 128))) {
              throw new Error("Invalid native quarantine history");
            }
            statuses.add(status.id);
          }
          identities.add(entry.id);
        }
      }
      result[chain] = state;
    }
    return result;
  }

  async getCheckpoint(chainId: number): Promise<NativeScanCheckpoint> {
    await this.queue;
    return (await this.load())[String(chainId)] || { block: 0, reconciliationBlock: 0 };
  }

  async getChainIds(): Promise<number[]> {
    await this.queue;
    return Object.keys(await this.load()).map(chain => {
      const chainId = Number(chain);
      if (!Number.isSafeInteger(chainId) || chainId <= 0 || String(chainId) !== chain) throw new Error("Invalid native journal chain ID");
      return chainId;
    });
  }

  async getHealth(): Promise<Record<string, NativeRedemptionHealth>> {
    await this.queue;
    const now = Date.now();
    return Object.fromEntries(Object.entries(await this.load()).map(([chain, state]) => {
      const pending = state.pendingRedemptions || [];
      const ages = pending.map(entry => entry.observedAt === undefined ? null : Math.max(0, now - entry.observedAt));
      const lag = state.confirmedHead === undefined ? null : Math.max(0, state.confirmedHead - state.block);
      const quarantined = (state.quarantinedLogs || []).filter(entry =>
        !entry.history.some(status => status.status === "replayed" || status.status === "reconciled"));
      return [chain, {
        localBlock: state.block,
        onchainBlock: state.lastObservedOnchainBlock ?? null,
        forwardBlock: state.block, confirmedHead: state.confirmedHead ?? null, forwardLag: lag,
        caughtUp: lag === 0,
        forwardStalled: lag !== null && lag > 0 && state.forwardProgressAt !== undefined && now - state.forwardProgressAt > HEALTH_POLL_TIMEOUT_MS,
        auditCursor: state.reconciliationBlock,
        auditStalled: state.auditProgressAt !== undefined && now - state.auditProgressAt > HEALTH_POLL_TIMEOUT_MS,
        pendingCount: pending.length,
        oldestPendingAgeMs: !ages.length || ages.some(age => age === null) ? null : ages.reduce<number>((oldest, age) => Math.max(oldest, age!), 0),
        quarantineCount: quarantined.length,
        oldestQuarantineAgeMs: quarantined.length
          ? Math.max(...quarantined.map(entry => Math.max(0, now - entry.firstSeenAt)))
          : null,
      }];
    }));
  }

  async listQuarantinedLogs(): Promise<Array<{ chainId: number; entry: NativeQuarantinedLog }>> {
    await this.queue;
    return Object.entries(await this.load()).flatMap(([chain, state]) =>
      (state.quarantinedLogs || []).map(entry => ({ chainId: Number(chain), entry })));
  }

  async reconcileQuarantinedLogById(
    externalId: string,
    actor: string,
    reason: string,
    now = Date.now(),
  ): Promise<NativeQuarantinedLog> {
    const separator = externalId.indexOf(":");
    const chainId = Number(externalId.slice(0, separator));
    const id = externalId.slice(separator + 1);
    if (separator <= 0 || !Number.isSafeInteger(chainId) || chainId <= 0 || !id) {
      throw new Error("Invalid native quarantine ID");
    }
    return this.reconcileQuarantinedLog(chainId, id, actor, reason, now);
  }

  async reconcileQuarantinedLog(
    chainId: number,
    id: string,
    actor: string,
    reason: string,
    now = Date.now(),
  ): Promise<NativeQuarantinedLog> {
    const normalizedActor = actor.trim();
    const normalizedReason = reason.trim();
    if (!Number.isSafeInteger(chainId) || chainId <= 0 || !id ||
        !normalizedActor || normalizedActor.length > 128 ||
        !normalizedReason || normalizedReason.length > 512 ||
        !Number.isSafeInteger(now) || now < 0) {
      throw new Error("Invalid native quarantine reconciliation");
    }
    const run = this.queue.then(async () => {
      const data = await this.load();
      const state = data[String(chainId)];
      const entry = state?.quarantinedLogs?.find(item => item.id === id);
      if (!entry) throw new Error("Native quarantined log not found");
      if (entry.history.some(status => status.status === "replayed")) {
        throw new Error("Native quarantined log already replayed");
      }
      if (entry.history.some(status => status.status === "reconciled")) {
        throw new Error("Native quarantined log already reconciled");
      }
      const reconciled = {
        ...entry,
        history: [...entry.history, {
          id: randomUUID(), status: "reconciled" as const, at: now,
          actor: normalizedActor, reason: normalizedReason,
        }],
      };
      state.quarantinedLogs = state.quarantinedLogs!.map(item => item.id === id ? reconciled : item);
      await this.persist(data);
      return reconciled;
    });
    this.queue = run.catch(() => undefined);
    return run;
  }

  async saveCheckpoint(chainId: number, state: NativeScanCheckpoint): Promise<void> {
    const run = this.queue.then(async () => {
      const data = await this.load();
      const current = data[String(chainId)];
      const quarantinedLogs = mergeQuarantines(current?.quarantinedLogs, state.quarantinedLogs);
      const { quarantinedLogs: _ignored, ...checkpoint } = state;
      data[String(chainId)] = {
        ...checkpoint,
        ...(quarantinedLogs.length ? { quarantinedLogs } : {}),
      };
      await this.persist(data);
    });
    this.queue = run.catch(() => undefined);
    return run;
  }
}

export const nativeBlockTrackingService = new NativeBlockTrackingService();
