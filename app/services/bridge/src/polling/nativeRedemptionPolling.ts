import { config, getChainConfirmations, getNativeRepresentationBridgeAddress, NATIVE_REDEMPTION_EVENT_SIGNATURE } from "../config";
import { getCurrentBlockNumber, getChainLogs, hasBlock, isChainConfigured } from "../services/rpcService";
import { getEnabledNativeChainIds } from "../services/cirrusService";
import { recordNativeDepositBatch } from "../services/bridgeService";
import { nativeBlockTrackingService } from "../services/nativeBlockTrackingService";
import { planLogWindows } from "./alchemyPolling";
import { NativeDepositArgs } from "../types";
import { logError, logInfo } from "../utils/logger";

const DEFAULT_NATIVE_LOGS_SPAN = 800;
const MAX_NATIVE_WINDOWS_PER_TICK = 30;

const decodeIndexedAddress = (topic: string): string => `0x${topic.slice(26)}`.toLowerCase();

const decodeNativeRedemptionData = (
  data: string,
): { amount: string; redemptionId: string } => {
  if (!data.startsWith("0x") || data.length < 130) {
    throw new Error(`Invalid log data: ${data}`);
  }

  return {
    amount: BigInt(`0x${data.slice(2, 66)}`).toString(),
    redemptionId: BigInt(`0x${data.slice(66, 130)}`).toString(),
  };
};

const parseNativeDepositLog = (chainId: number, log: any): NativeDepositArgs | null => {
  if (!log.transactionHash || log.topics.length < 4) {
    return null;
  }

  const { amount, redemptionId } = decodeNativeRedemptionData(log.data);

  return {
    externalChainId: chainId,
    externalBridge: log.address.toLowerCase(),
    externalRedemptionId: redemptionId,
    externalSender: decodeIndexedAddress(log.topics[2]),
    representationToken: decodeIndexedAddress(log.topics[1]),
    externalTxHash: log.transactionHash,
    stratoRecipient: decodeIndexedAddress(log.topics[3]),
    stratoTokenAmount: amount,
  };
};

const pollChainNativeRedemptions = async (chainId: number) => {
  const nativeRepresentationBridge = getNativeRepresentationBridgeAddress(chainId);
  if (!nativeRepresentationBridge) {
    return;
  }
  if (!isChainConfigured(chainId)) {
    return;
  }

  const currentBlock = await getCurrentBlockNumber(chainId);
  const confirmations = getChainConfirmations(chainId);
  const targetBlock = currentBlock - confirmations;
  const lastProcessedBlock = await nativeBlockTrackingService.getLastProcessedBlock(chainId);

  if (targetBlock <= 0 || lastProcessedBlock >= targetBlock) {
    return;
  }

  const span = Number(process.env[`CHAIN_${chainId}_LOGS_SPAN`]) || DEFAULT_NATIVE_LOGS_SPAN;
  const windows = planLogWindows(lastProcessedBlock + 1, targetBlock, span, MAX_NATIVE_WINDOWS_PER_TICK);

  for (const [fromBlock, toBlock] of windows) {
    if (!(await hasBlock(chainId, toBlock))) {
      logInfo("NativeRedemptionPolling", `RPC node behind target block ${toBlock} on chain ${chainId}; retrying next tick`);
      break;
    }

    const logs = await getChainLogs(
      chainId,
      fromBlock,
      toBlock,
      nativeRepresentationBridge,
      NATIVE_REDEMPTION_EVENT_SIGNATURE,
    );

    const deposits = logs
      .map((log) => parseNativeDepositLog(chainId, log))
      .filter((deposit): deposit is NativeDepositArgs => deposit !== null);

    if (deposits.length > 0) {
      let recorded = 0;
      for (const deposit of deposits) {
        try {
          await recordNativeDepositBatch([deposit]);
          recorded++;
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          // Only skip permanent per-deposit or idempotent contract rejections;
          // rethrow pause, asset-disabled, auth, missing-asset, and RPC errors so the block pointer retries.
          const permanentRejectionReasons = [
            "SNB: duplicate deposit",
            "SNB: invalid strato recipient",
            "SNB: invalid external sender",
            "SNB: invalid external tx hash",
            "SNB: invalid representation token",
            "SNB: invalid strato token amount",
            "SNB: invalid redemption id",
            "SNB: wrong external bridge",
            "SNB: wrong representation token",
            "SNCV: invalid unlock recipient",
          ];
          const isPermanentRejection = permanentRejectionReasons.some((reason) => msg.includes(reason));
          logError("NativeRedemptionPolling", err as Error, {
            operation: "recordNativeDeposit",
            chainId,
            externalRedemptionId: deposit.externalRedemptionId,
            externalTxHash: deposit.externalTxHash,
            quarantined: isPermanentRejection,
          });
          if (!isPermanentRejection) throw err;
        }
      }
      logInfo(
        "NativeRedemptionPolling",
        `Recorded ${recorded}/${deposits.length} native redemption deposits for chain ${chainId} (blocks ${fromBlock}-${toBlock})`,
      );
    }

    await nativeBlockTrackingService.updateLastProcessedBlockLocally(chainId, toBlock);
  }
};

export const startNativeRedemptionPolling = () => {
  const poll = async () => {
    try {
      const enabledChainIds = await getEnabledNativeChainIds();

      await Promise.all(
        enabledChainIds.map(async (chainId) => {
          if (!chainId) {
            return;
          }

          await pollChainNativeRedemptions(Number(chainId));
        }),
      );
    } catch (error) {
      logError("NativeRedemptionPolling", error as Error, {
        operation: "startNativeRedemptionPolling",
      });
    }
  };

  const run = async () => {
    await poll();
    setTimeout(run, config.polling.bridgeInInterval);
  };

  void run();

  logInfo("NativeRedemptionPolling", "Started native redemption polling");
};
