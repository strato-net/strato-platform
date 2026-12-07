import { promises as fs } from 'fs';
import path from 'path';
import { randomUUID } from 'crypto';
import { logInfo, logError } from '../utils/logger';
import { config } from '../config';
import { execute } from '../utils/stratoHelper';

const BLOCK_TRACKING_FILE = 'lastProcessedBlocks.json';
const DATA_DIR = path.join(process.cwd(), 'data');
const BLOCK_TRACKING_PATH = path.join(DATA_DIR, BLOCK_TRACKING_FILE);

interface BlockTrackingEntry {
  block: number;
  lastOnchainBlock?: number;
  lastOnchainCursorUpdatedAt?: number;
}

type BlockTrackingData = Record<string, BlockTrackingEntry>;

export class BlockTrackingService {
  private queue: Promise<unknown> = Promise.resolve();

  constructor(private readonly file = BLOCK_TRACKING_PATH) {}

  private async loadBlockData(): Promise<BlockTrackingData> {
    try {
      const raw: Record<string, number | BlockTrackingEntry> = JSON.parse(await fs.readFile(this.file, 'utf-8'));
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new Error("Invalid block tracking journal");
      return Object.fromEntries(Object.entries(raw).map(([chainId, value]) => {
        const entry = typeof value === "number" ? { block: value } : value;
        if (!/^\d+$/.test(chainId) || !entry ||
            !Number.isSafeInteger(entry.block) || entry.block < 0 ||
            [entry.lastOnchainBlock, entry.lastOnchainCursorUpdatedAt]
              .some(item => item !== undefined && (!Number.isSafeInteger(item) || item < 0))) {
          throw new Error("Invalid block tracking journal");
        }
        return [chainId, entry];
      }));
    } catch (error: any) {
      if (error?.code === "ENOENT") return {};
      throw error;
    }
  }

  private async saveBlockData(data: BlockTrackingData): Promise<void> {
    await fs.mkdir(path.dirname(this.file), { recursive: true });
    const temporaryPath = `${this.file}.${randomUUID()}.tmp`;
    try {
      const file = await fs.open(temporaryPath, "wx", 0o600);
      try { await file.writeFile(JSON.stringify(data, null, 2)); await file.sync(); }
      finally { await file.close(); }
      await fs.rename(temporaryPath, this.file);
      const directory = await fs.open(path.dirname(this.file), "r");
      try { await directory.sync(); } finally { await directory.close(); }
      logInfo('BlockTrackingService', `Saved block tracking data to ${BLOCK_TRACKING_FILE}`);
    } catch (error) {
      logError('BlockTrackingService', error as Error, {
        operation: 'saveBlockData',
        filePath: this.file,
      });
      throw error;
    } finally {
      await fs.unlink(temporaryPath).catch(error => {
        if (error.code !== "ENOENT") throw error;
      });
    }
  }

  async getLastProcessedBlock(chainId: number): Promise<number> {
    await this.queue;
    const data = await this.loadBlockData();
    return data[chainId.toString()]?.block || 0;
  }

  async updateLastProcessedBlockLocally(chainId: number, blockNumber: number): Promise<void> {
    if (!Number.isSafeInteger(chainId) || chainId <= 0 ||
        !Number.isSafeInteger(blockNumber) || blockNumber < 0) throw new Error("Invalid local block cursor");
    const run = this.queue.then(async () => {
      const data = await this.loadBlockData();
      const key = chainId.toString();
      data[key] = { ...data[key], block: blockNumber };
      await this.saveBlockData(data);
      logInfo('BlockTrackingService', `Updated local lastProcessedBlock for chain ${chainId}: ${blockNumber}`);
    });
    this.queue = run.catch(() => undefined);
    return run;
  }

  async getEffectiveLastProcessedBlock(chainId: number, blockchainLastBlock: number): Promise<number> {
    const localLastBlock = await this.getLastProcessedBlock(chainId);
    return Math.max(localLastBlock, blockchainLastBlock);
  }

  async getEffectiveOnchainBlock(chainId: number, blockchainLastBlock: number): Promise<number> {
    await this.queue;
    const data = await this.loadBlockData();
    return Math.max(blockchainLastBlock, data[chainId.toString()]?.lastOnchainBlock || 0);
  }

  async getLastOnchainCursorUpdatedAt(chainId: number): Promise<number> {
    await this.queue;
    return (await this.loadBlockData())[chainId.toString()]?.lastOnchainCursorUpdatedAt || 0;
  }

  async recordOnchainCursorUpdate(chainId: number, blockNumber: number, updatedAt = Date.now()): Promise<void> {
    if (!Number.isSafeInteger(chainId) || chainId <= 0 ||
        !Number.isSafeInteger(blockNumber) || blockNumber < 0 ||
        !Number.isSafeInteger(updatedAt) || updatedAt < 0) throw new Error("Invalid on-chain block cursor update");
    const run = this.queue.then(async () => {
      const data = await this.loadBlockData();
      const key = chainId.toString();
      data[key] = {
        ...data[key],
        block: data[key]?.block || 0,
        lastOnchainBlock: Math.max(data[key]?.lastOnchainBlock || 0, blockNumber),
        lastOnchainCursorUpdatedAt: updatedAt,
      };
      await this.saveBlockData(data);
    });
    this.queue = run.catch(() => undefined);
    return run;
  }

  async updateLastProcessedBlockOnBlockchain(chainId: number, blockNumber: number): Promise<void> {
    await execute({
      contractName: "ExternalAssetBridge",
      contractAddress: config.externalAssetBridge.address!,
      method: "setLastProcessedBlock",
      args: {
        externalChainId: chainId,
        lastProcessedBlock: blockNumber,
      },
    });

    logInfo(
      "BlockTrackingService",
      `Updated lastProcessedBlock on blockchain for chain ${chainId}: ${blockNumber}`,
    );
  }
}

export const blockTrackingService = new BlockTrackingService();
