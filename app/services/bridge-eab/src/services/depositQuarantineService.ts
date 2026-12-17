import { promises as fs } from "fs";
import path from "path";
import { randomUUID } from "crypto";
import { RawDepositLog } from "./depositEventService";
import { logError } from "../utils/logger";
import { ActionDepositArgs, DepositArgs } from "../types";

const DATA_DIR = path.join(process.cwd(), "data");
const QUARANTINE_PATH = path.join(DATA_DIR, "depositQuarantine.json");
const LEGACY_QUARANTINE_PATH = path.join(DATA_DIR, "depositQuarantine.jsonl");

export type DepositQuarantineStatus =
  | { id: string; status: "quarantined"; at: number; reason: string }
  | { id: string; status: "replayed" | "review_handoff"; at: number }
  | { id: string; status: "reconciled"; at: number; actor: string; reason: string };

export interface RawDepositQuarantine {
  id: string;
  type: "raw";
  externalChainId: number;
  block: number;
  firstSeenAt: number;
  reason: string;
  log: RawDepositLog;
  history: DepositQuarantineStatus[];
}

export interface ParsedDepositQuarantine {
  id: string;
  type: "deposit";
  externalChainId: number;
  block: number;
  firstSeenAt: number;
  reason: string;
  deposit: DepositArgs | ActionDepositArgs;
  history: DepositQuarantineStatus[];
}

export type DepositQuarantineRecord = RawDepositQuarantine | ParsedDepositQuarantine;
type QuarantineJournal = Record<string, DepositQuarantineRecord>;

const normalize = (value: string) => value.toLowerCase().replace(/^0x/, "");
const rawId = (chainId: number, log: RawDepositLog) =>
  `raw:${chainId}:${normalize(log.transactionHash)}:${BigInt(log.logIndex).toString()}`;
const depositId = (deposit: DepositArgs) =>
  `deposit:${deposit.externalChainId}:${normalize(deposit.depositRouter)}:${deposit.depositId}`;
const released = (record: RawDepositQuarantine) =>
  record.history.some(status => status.status === "replayed" || status.status === "reconciled");
const evidence = (record: DepositQuarantineRecord, withDetectedAt = true) => JSON.stringify(record.type === "raw"
  ? { type: record.type, externalChainId: record.externalChainId, block: record.block, log: record.log }
  : { type: record.type, externalChainId: record.externalChainId, block: record.block,
      deposit: withDetectedAt ? record.deposit : { ...record.deposit, detectedAt: undefined } });

export class DepositQuarantineService {
  private queue: Promise<unknown> = Promise.resolve();
  private readonly loggedParsedConflicts = new Set<string>();

  constructor(
    private readonly file = QUARANTINE_PATH,
    private readonly legacyFile = LEGACY_QUARANTINE_PATH,
  ) {}

  private validate(journal: QuarantineJournal): QuarantineJournal {
    for (const [id, record] of Object.entries(journal)) {
      if (!record || record.id !== id || !Number.isSafeInteger(record.externalChainId) ||
          record.externalChainId <= 0 || !Number.isSafeInteger(record.block) || record.block < 0 ||
          !Number.isSafeInteger(record.firstSeenAt) || record.firstSeenAt < 0 ||
          typeof record.reason !== "string" || !record.reason.length || record.reason.length > 512 ||
          !Array.isArray(record.history) || !record.history.length ||
          record.history[0].status !== "quarantined") throw new Error("Invalid deposit quarantine journal");
      if (record.type === "raw") {
        if (record.id !== rawId(record.externalChainId, record.log) ||
            Number(BigInt(record.log.blockNumber)) !== record.block) throw new Error("Invalid raw deposit quarantine");
      } else if (record.type === "deposit") {
        if (record.id !== depositId(record.deposit) ||
            record.deposit.externalBlockNumber !== record.block) throw new Error("Invalid parsed deposit quarantine");
      } else throw new Error("Invalid deposit quarantine type");
      const statuses = new Set<string>();
      for (const status of record.history) {
        if (!status?.id || statuses.has(status.id) || !Number.isSafeInteger(status.at) || status.at < 0 ||
            !["quarantined", "replayed", "review_handoff", "reconciled"].includes(status.status) ||
            ((status.status === "quarantined" || status.status === "reconciled") &&
              (typeof status.reason !== "string" || !status.reason.length || status.reason.length > 512)) ||
            (status.status === "reconciled" &&
              (typeof status.actor !== "string" || !status.actor.length || status.actor.length > 128))) {
          throw new Error("Invalid deposit quarantine history");
        }
        if ((record.type === "raw" && status.status === "review_handoff") ||
            (record.type === "deposit" && !["quarantined", "review_handoff"].includes(status.status))) {
          throw new Error("Invalid deposit quarantine lifecycle");
        }
        statuses.add(status.id);
      }
    }
    return journal;
  }

  private fromLegacy(value: any, index: number): DepositQuarantineRecord | undefined {
    const at = Number.isFinite(Date.parse(value?.quarantinedAt)) ? Date.parse(value.quarantinedAt) : 0;
    const reason = String(value?.reason || "Legacy quarantine").slice(0, 512);
    if (value?.log && Number.isSafeInteger(Number(value.externalChainId))) {
      const externalChainId = Number(value.externalChainId);
      const log = value.log as RawDepositLog;
      return {
        id: rawId(externalChainId, log), type: "raw", externalChainId,
        block: Number(BigInt(log.blockNumber)), firstSeenAt: at, reason, log,
        history: [{ id: `legacy-${index}`, status: "quarantined", at, reason }],
      };
    }
    if (value?.deposit && Number.isSafeInteger(Number(value.externalChainId))) {
      const deposit = value.deposit as DepositArgs | ActionDepositArgs;
      return {
        id: depositId(deposit), type: "deposit", externalChainId: Number(value.externalChainId),
        block: deposit.externalBlockNumber, firstSeenAt: at, reason, deposit,
        history: [{ id: `legacy-${index}`, status: "quarantined", at, reason }],
      };
    }
    return undefined;
  }

  private async load(): Promise<QuarantineJournal> {
    try {
      const value = JSON.parse(await fs.readFile(this.file, "utf8"));
      if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Invalid deposit quarantine journal");
      return this.validate(value);
    } catch (error: any) {
      if (error?.code !== "ENOENT") throw error;
    }
    try {
      const lines = (await fs.readFile(this.legacyFile, "utf8")).split("\n").filter(Boolean);
      const records = lines.map((line, index) => this.fromLegacy(JSON.parse(line), index)).filter(
        (record): record is DepositQuarantineRecord => !!record,
      );
      const journal: QuarantineJournal = {};
      for (const record of records) {
        const existing = journal[record.id];
        // The legacy file gained a line per retry, each with that retry's detectedAt.
        if (existing && evidence(existing, false) !== evidence(record, false)) {
          throw new Error(`Conflicting legacy deposit quarantine evidence: ${record.id}`);
        }
        if (!existing || record.firstSeenAt < existing.firstSeenAt) journal[record.id] = record;
      }
      return journal;
    } catch (error: any) {
      if (error?.code === "ENOENT") return {};
      throw error;
    }
  }

  private async persist(journal: QuarantineJournal): Promise<void> {
    await fs.mkdir(path.dirname(this.file), { recursive: true });
    const temporaryPath = `${this.file}.${randomUUID()}.tmp`;
    try {
      const file = await fs.open(temporaryPath, "wx", 0o600);
      try { await file.writeFile(JSON.stringify(journal, null, 2)); await file.sync(); }
      finally { await file.close(); }
      await fs.rename(temporaryPath, this.file);
      const directory = await fs.open(path.dirname(this.file), "r");
      try { await directory.sync(); } finally { await directory.close(); }
    } finally {
      await fs.unlink(temporaryPath).catch(error => {
        if (error.code !== "ENOENT") throw error;
      });
    }
  }

  private update(action: (journal: QuarantineJournal) => boolean): Promise<void> {
    const run = this.queue.then(async () => {
      const journal = await this.load();
      if (action(journal)) await this.persist(journal);
    });
    this.queue = run.catch(() => undefined);
    return run;
  }

  async quarantineLog(externalChainId: number, log: RawDepositLog, reason: string): Promise<void> {
    const id = rawId(externalChainId, log);
    const normalizedReason = reason.slice(0, 512);
    let added = false;
    await this.update(journal => {
      const existing = journal[id];
      if (existing) {
        const proposed: RawDepositQuarantine = {
          id, type: "raw", externalChainId, block: Number(BigInt(log.blockNumber)),
          firstSeenAt: existing.firstSeenAt, reason: existing.reason, log,
          history: existing.history,
        };
        if (existing.type !== "raw" || evidence(existing) !== evidence(proposed)) {
          throw new Error(`Conflicting quarantined deposit log: ${id}`);
        }
        return false;
      }
      const at = Date.now();
      journal[id] = {
        id, type: "raw", externalChainId, block: Number(BigInt(log.blockNumber)),
        firstSeenAt: at, reason: normalizedReason, log,
        history: [{ id: randomUUID(), status: "quarantined", at, reason: normalizedReason }],
      };
      added = true;
      return true;
    });
    if (!added) return;
    logError("DepositQuarantine", new Error(`External deposit log quarantined: ${normalizedReason}`), {
      externalChainId, depositRouter: log.address, externalTxHash: log.transactionHash,
      blockNumber: log.blockNumber, logIndex: log.logIndex,
    });
  }

  async quarantineDeposit(deposit: DepositArgs | ActionDepositArgs, reason: string): Promise<void> {
    const id = depositId(deposit);
    const normalizedReason = reason.slice(0, 512);
    let conflict = false;
    await this.update(journal => {
      const existing = journal[id];
      if (existing) {
        if (existing.type !== "deposit" || evidence(existing) !== evidence({
          ...existing, deposit,
        })) conflict = true;
        return false;
      }
      const at = Date.now();
      journal[id] = {
        id, type: "deposit", externalChainId: Number(deposit.externalChainId),
        block: deposit.externalBlockNumber, firstSeenAt: at, reason: normalizedReason, deposit,
        history: [{ id: randomUUID(), status: "quarantined", at, reason: normalizedReason }],
      };
      return true;
    });
    if (conflict && !this.loggedParsedConflicts.has(id)) {
      this.loggedParsedConflicts.add(id);
      logError("DepositQuarantine", new Error(`Conflicting quarantined deposit evidence retained first record: ${id}`), {
        externalChainId: deposit.externalChainId,
        depositRouter: deposit.depositRouter,
        depositId: deposit.depositId,
      });
    }
  }

  async listRawForRetry(externalChainId: number): Promise<RawDepositQuarantine[]> {
    await this.queue;
    return Object.values(await this.load()).filter((record): record is RawDepositQuarantine =>
      record.type === "raw" && record.externalChainId === externalChainId &&
      !record.history.some(status => status.status === "replayed"));
  }

  async oldestUnresolvedRawBlock(externalChainId: number): Promise<number | undefined> {
    const records = (await this.listRawForRetry(externalChainId)).filter(record => !released(record));
    return records.length ? Math.min(...records.map(record => record.block)) : undefined;
  }

  async list(): Promise<DepositQuarantineRecord[]> {
    await this.queue;
    return Object.values(await this.load()).sort((a, b) => a.firstSeenAt - b.firstSeenAt || a.id.localeCompare(b.id));
  }

  async reconcileRaw(id: string, actor: string, reason: string, now = Date.now()): Promise<RawDepositQuarantine> {
    const normalizedActor = actor.trim();
    const normalizedReason = reason.trim();
    if (!id || !normalizedActor || normalizedActor.length > 128 ||
        !normalizedReason || normalizedReason.length > 512 ||
        !Number.isSafeInteger(now) || now < 0) throw new Error("Invalid deposit quarantine reconciliation");
    const run = this.queue.then(async () => {
      const journal = await this.load();
      const record = journal[id];
      if (!record || record.type !== "raw") throw new Error("Raw deposit quarantine not found");
      if (record.history.some(status => status.status === "replayed")) {
        throw new Error("Raw deposit quarantine already replayed");
      }
      if (record.history.some(status => status.status === "reconciled")) {
        throw new Error("Raw deposit quarantine already reconciled");
      }
      record.history.push({
        id: randomUUID(), status: "reconciled", at: now,
        actor: normalizedActor, reason: normalizedReason,
      });
      await this.persist(journal);
      return record;
    });
    this.queue = run.catch(() => undefined);
    return run;
  }

  async markRawTransactionReplayed(externalChainId: number, transactionHash: string): Promise<void> {
    const normalizedHash = normalize(transactionHash);
    await this.update(journal => {
      let changed = false;
      for (const record of Object.values(journal)) {
        if (record.type !== "raw" || record.externalChainId !== externalChainId ||
            normalize(record.log.transactionHash) !== normalizedHash ||
            record.history.some(status => status.status === "replayed")) continue;
        record.history.push({ id: randomUUID(), status: "replayed", at: Date.now() });
        changed = true;
      }
      return changed;
    });
  }

  async markDepositReviewHandoff(deposit: DepositArgs): Promise<void> {
    const id = depositId(deposit);
    await this.update(journal => {
      const record = journal[id];
      if (record?.type !== "deposit" ||
          record.history.some(status => status.status === "review_handoff")) return false;
      record.history.push({ id: randomUUID(), status: "review_handoff", at: Date.now() });
      return true;
    });
  }
}

export const depositQuarantineService = new DepositQuarantineService();
export const quarantineDepositLog = depositQuarantineService.quarantineLog.bind(depositQuarantineService);
export const quarantineDeposit = depositQuarantineService.quarantineDeposit.bind(depositQuarantineService);
