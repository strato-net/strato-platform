import {
  normalizeCallTracerResult,
  normalizeParityTraces,
  receiptFingerprint,
  traceFingerprint,
  sanitizeRpcError,
} from "../utils/rpcEvidence";
export { receiptFingerprint, traceFingerprint } from "../utils/rpcEvidence";
import { JsonRpcProvider } from "ethers";
import { fetch } from "../utils/api";
import { getChainRpcUrl, getChainRpcUrls, RPC_BATCH_LIMIT, TRACE_RPC_PROBE_BLOCKS, TRACE_RPC_PROBE_TRANSACTIONS_PER_BLOCK } from "../config";
import type { TransactionTraceResult } from "../types";
import { ensureHexPrefix, decimalToHex } from "../utils/utils";

const chainProviders = new Map<string, JsonRpcProvider>();

export const getChainProvider = (chainId: number | bigint | string): JsonRpcProvider => {
  const url = getChainRpcUrl(BigInt(chainId));
  const key = `${BigInt(chainId)}:${url}`;
  let provider = chainProviders.get(key);
  if (!provider) {
    provider = new JsonRpcProvider(url, undefined, { cacheTimeout: -1 });
    chainProviders.set(key, provider);
  }
  return provider;
};

export const closeChainProviders = (): void => {
  for (const provider of chainProviders.values()) provider.destroy();
  chainProviders.clear();
};

// JSON-RPC errors arrive with HTTP 200 — never coerce one into an empty result
const unwrapRpcResult = (response: any, method: string, chainId: number): any => {
  if (!response || response.error || !("result" in response)) {
    throw new Error(
      `${method} failed on chain ${chainId}: ${JSON.stringify(response?.error ?? response ?? null)}`,
    );
  }
  return response.result;
};

// Get current block number for a chain
export const getCurrentBlockNumber = async (
  chainId: number,
): Promise<number> => {
  const rpcUrl = getChainRpcUrl(chainId);
  const response: any = await fetch.post(rpcUrl, {
    jsonrpc: "2.0",
    id: 1,
    method: "eth_blockNumber",
    params: [],
  });
  return parseInt(unwrapRpcResult(response, "eth_blockNumber", chainId) || "0", 16);
};

export const getBlockTimestamp = async (
  chainId: number,
  blockNumber: number,
): Promise<number> => {
  const response: any = await fetch.post(getChainRpcUrl(chainId), {
    jsonrpc: "2.0",
    id: 1,
    method: "eth_getBlockByNumber",
    params: [decimalToHex(blockNumber.toString()), false],
  });
  if (!response?.result?.timestamp) {
    throw new Error(`Block ${blockNumber} not found on chain ${chainId}`);
  }
  return Number(BigInt(response.result.timestamp)) * 1000;
};

// Get logs for a specific chain
export const getChainLogs = async (
  chainId: number,
  fromBlock: number,
  toBlock: number,
  depositRouter: string | string[],
  eventSignatures: string | string[],
): Promise<any[]> => {
  const rpcUrl = getChainRpcUrl(chainId);

  // Ensure depositRouter has 0x prefix
  const formattedAddress = Array.isArray(depositRouter)
    ? depositRouter.map(ensureHexPrefix)
    : ensureHexPrefix(depositRouter);

  const response: any = await fetch.post(rpcUrl, {
    jsonrpc: "2.0",
    id: 1,
    method: "eth_getLogs",
    params: [
      {
        fromBlock: decimalToHex(fromBlock.toString()),
        toBlock: decimalToHex(toBlock.toString()),
        topics: [eventSignatures],
        address: formattedAddress,
      },
    ],
  });
  return unwrapRpcResult(response, "eth_getLogs", chainId) || [];
};

export const getVerificationBlockNumber = async (chainId: number): Promise<number> => {
  const heads = await Promise.all(getChainRpcUrls(chainId).map(async (url) => {
    const value = unwrapRpcResult(await fetch.post(url, {
      jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [],
    }), "eth_blockNumber", chainId);
    if (typeof value !== "string" || !/^0x[0-9a-f]+$/i.test(value)) throw new Error("Invalid verification head");
    const head = Number(BigInt(value));
    if (!Number.isSafeInteger(head)) throw new Error("Invalid verification head");
    return head;
  }));
  return Math.min(...heads);
};

export const getFinalizedBlockNumber = async (chainId: number): Promise<number> => {
  const urls = [...new Set(getChainRpcUrls(chainId))];
  const finalized = await Promise.all(urls.map(async (url) => {
    const [block, latest] = await Promise.all([
      fetch.post(url, {
        jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber", params: ["finalized", false],
      }).then((response) => unwrapRpcResult(response, "eth_getBlockByNumber(finalized)", chainId)),
      fetch.post(url, {
        jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: [],
      }).then((response) => unwrapRpcResult(response, "eth_blockNumber", chainId)),
    ]);
    if (!block || !/^0x[0-9a-f]+$/i.test(block.number || "") ||
        !/^0x[0-9a-f]{64}$/i.test(block.hash || "") ||
        !/^0x[0-9a-f]+$/i.test(latest || "")) {
      throw new Error(`Finalized block is unavailable on chain ${chainId}`);
    }
    const number = Number(BigInt(block.number));
    if (!Number.isSafeInteger(number) || BigInt(block.number) > BigInt(latest)) {
      throw new Error(`Finalized block is invalid on chain ${chainId}`);
    }
    const canonical = unwrapRpcResult(await fetch.post(url, {
      jsonrpc: "2.0",
      id: 1,
      method: "eth_getBlockByNumber",
      params: [decimalToHex(String(number)), false],
    }), "eth_getBlockByNumber(finalized height)", chainId);
    if (!canonical || !/^0x[0-9a-f]+$/i.test(canonical.number || "") ||
        BigInt(canonical.number) !== BigInt(number) ||
        String(canonical.hash || "").toLowerCase() !== block.hash.toLowerCase()) {
      throw new Error(`Finalized block is not canonical on chain ${chainId}`);
    }
    return number;
  }));
  const commonNumber = Math.min(...finalized);
  await getVerifiedBlockHash(chainId, commonNumber);
  return commonNumber;
};

// Batch get transaction receipts
export const getTransactionReceiptsBatch = async (
  chainId: number,
  txHashes: string[],
): Promise<Map<string, any> & { lagging?: Set<string> }> => {
  const providerResults = await Promise.all(
    getChainRpcUrls(chainId).map(async (rpcUrl) => {
      const receipts = new Map<string, any>();
      for (let i = 0; i < txHashes.length; i += RPC_BATCH_LIMIT) {
        const batch = txHashes.slice(i, i + RPC_BATCH_LIMIT);
        const batchRequest = batch.map((txHash, index) => ({
          jsonrpc: "2.0",
          id: index + 1,
          method: "eth_getTransactionReceipt",
          params: [ensureHexPrefix(txHash)],
        }));
        const response: any = await fetch.post(rpcUrl, batchRequest);
        const rpcError = Array.isArray(response)
          ? response.find((item) => item?.error)?.error
          : response?.error;
        if (rpcError) {
          throw new Error(
            `Receipt RPC failed on chain ${chainId}: code=${Number(rpcError.code)} message=${sanitizeRpcError(rpcError.message, rpcUrl)}`,
          );
        }
        // A reply that does not answer every request exactly once is a failed read, not a missing receipt.
        const answered = new Set<number>();
        for (const item of Array.isArray(response) ? response : []) {
          const index = Number(item?.id) - 1;
          if (!Number.isInteger(index) || index < 0 || index >= batch.length || answered.has(index) ||
              !("result" in item)) break;
          answered.add(index);
          if (item.result) receipts.set(batch[index], item.result);
        }
        if (!Array.isArray(response) || response.length !== batch.length || answered.size !== batch.length) {
          throw new Error(`Receipt RPC returned a malformed batch on chain ${chainId}`);
        }
      }
      return receipts;
    }),
  );

  const result = new Map<string, any>();
  // Hashes some RPCs have a receipt for and others do not yet: no entry in the result, but not absent either.
  const lagging = new Set<string>();
  for (const txHash of txHashes) {
    const receipts = providerResults.map((provider) => provider.get(txHash));
    const first = receipts[0];
    const allPresent = receipts.every(Boolean);
    if (first && allPresent && receipts.every(
      (receipt) => receiptFingerprint(receipt) === receiptFingerprint(first),
    )) {
      result.set(txHash, first);
    } else if (first && allPresent) {
      result.set(txHash, { ...first, __rpcDisagreement: true });
    } else if (receipts.some(Boolean)) {
      lagging.add(txHash);
    }
  }
  return Object.assign(result, { lagging });
};

// Batch get internal transactions
export const getInternalTransactionsBatch = async (
  chainId: number,
  txHashes: string[],
): Promise<Map<string, TransactionTraceResult>> => {
  if (txHashes.length === 0) return new Map();
  const hashes = [...new Set(txHashes)];
  const providers = await Promise.all(getChainRpcUrls(chainId).map(async (url) => {
    const context = `trace_transaction chain=${chainId} provider=${new URL(url).hostname}`;
    const results = new Map<string, TransactionTraceResult>();
    for (let offset = 0; offset < hashes.length; offset += RPC_BATCH_LIMIT) {
      const batch = hashes.slice(offset, offset + RPC_BATCH_LIMIT);
      const requests = batch.map((hash, index) => ({
        jsonrpc: "2.0",
        id: index + 1,
        method: "trace_transaction",
        params: [ensureHexPrefix(hash)],
      }));
      try {
        let response: any = await fetch.post(url, requests);
        const fallbackIds = new Set<number>();
        if (!Array.isArray(response)) {
          if (Number(response?.error?.code) === -32601) {
            fallbackIds.clear();
            batch.forEach((_hash, index) => fallbackIds.add(index + 1));
            response = [];
          } else {
            throw new Error(`Invalid trace RPC response${response?.error ? ` code=${Number(response.error.code)} message=${sanitizeRpcError(response.error.message, url)}` : ""}`);
          }
        }
        const seenIds = new Set<number>();
        for (const item of response) {
          const index = Number(item?.id) - 1;
          if (!Number.isInteger(index) || index < 0 || index >= batch.length) continue;
          const hash = batch[index];
          const txContext = `${context} tx=${hash}`;
          if (seenIds.has(index + 1)) {
            fallbackIds.delete(index + 1);
            results.set(hash, new Error(`${txContext}: Duplicate trace RPC response`));
          } else if (Number(item?.error?.code) === -32601) {
            fallbackIds.add(index + 1);
          } else if (item.error) {
            results.set(hash, new Error(`${txContext}: Trace RPC failed code=${Number(item.error.code)} message=${sanitizeRpcError(item.error.message, url)}`));
          } else {
            try {
              const traces = normalizeParityTraces(item.result);
              if (!traces.length) throw new Error("Empty trace");
              results.set(hash, traces);
            } catch {
              results.set(hash, new Error(`${txContext}: Invalid trace RPC evidence`));
            }
          }
          seenIds.add(index + 1);
        }
        if (fallbackIds.size) {
          const fallbackRequests = requests
            .filter((request) => fallbackIds.has(request.id))
            .map((request) => ({
              ...request,
              method: "debug_traceTransaction",
              params: [request.params[0], { tracer: "callTracer" }],
            }));
          const fallbackResponse: any = await fetch.post(url, fallbackRequests);
          if (!Array.isArray(fallbackResponse)) {
            throw new Error(`Invalid callTracer RPC response${fallbackResponse?.error ? ` code=${Number(fallbackResponse.error.code)} message=${sanitizeRpcError(fallbackResponse.error.message, url)}` : ""}`);
          }
          const fallbackSeen = new Set<number>();
          for (const item of fallbackResponse) {
            const index = Number(item?.id) - 1;
            if (!fallbackIds.has(index + 1)) continue;
            const hash = batch[index];
            const txContext = `${context} tx=${hash}`;
            if (fallbackSeen.has(index + 1)) {
              results.set(hash, new Error(`${txContext}: Duplicate callTracer RPC response`));
            } else if (item.error) {
              results.set(hash, new Error(`${txContext}: callTracer RPC failed code=${Number(item.error.code)} message=${sanitizeRpcError(item.error.message, url)}`));
            } else {
              try {
                const traces = normalizeCallTracerResult(item.result);
                if (!traces.length) throw new Error("Empty trace");
                results.set(hash, traces);
              } catch {
                results.set(hash, new Error(`${txContext}: Invalid callTracer RPC evidence`));
              }
            }
            fallbackSeen.add(index + 1);
          }
        }
        for (const hash of batch) {
          if (!results.has(hash)) results.set(hash, new Error(`${context} tx=${hash}: Missing trace RPC response`));
        }
      } catch (error) {
        for (const hash of batch) {
          results.set(hash, new Error(`${context} tx=${hash}: ${sanitizeRpcError(error, url)}`));
        }
      }
    }
    return results;
  }));
  const result = new Map<string, TransactionTraceResult>();
  for (const hash of hashes) {
    const traces = providers.map((provider) => provider.get(hash)!);
    const error = traces.find((value) => value instanceof Error);
    if (error) {
      result.set(hash, error);
    } else if (traces.some((value) => traceFingerprint(value as any[]) !== traceFingerprint(traces[0] as any[]))) {
      result.set(hash, new Error(`Trace RPC disagreement chain=${chainId} tx=${hash}`));
    } else {
      result.set(hash, traces[0]);
    }
  }
  return result;
};

// Check if chain RPC is configured
export const isChainConfigured = (chainId: number): boolean => {
  try {
    getChainRpcUrl(chainId);
    return true;
  } catch {
    return false;
  }
};

export const validateVerificationRpcEndpoints = async (
  chainId: number,
  requireTrace = true,
): Promise<void> => {
  const urls = getChainRpcUrls(chainId);
  if (new Set(urls.map((url) => new URL(url).hostname)).size < 2) {
    throw new Error("At least two distinct verification RPC hosts are required");
  }
  await Promise.all(urls.map(async (url) => {
    if (new URL(url).protocol !== "https:") throw new Error("Verification RPC must use HTTPS");
    try {
      const result: any = await fetch.post(url, { jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] });
      if (result.error || BigInt(result.result) !== BigInt(chainId)) throw new Error("Verification RPC chain ID mismatch");
      const finalized = unwrapRpcResult(await fetch.post(url, {
        jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber", params: ["finalized", false],
      }), "eth_getBlockByNumber(finalized)", chainId);
      if (!finalized || !/^0x[0-9a-f]+$/i.test(finalized.number || "") ||
          !/^0x[0-9a-f]{64}$/i.test(finalized.hash || "")) {
        throw new Error("Verification RPC finalized block is unavailable");
      }
      if (!requireTrace) return;
      let block = unwrapRpcResult(await fetch.post(url, {
        jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber", params: ["latest", false],
      }), "eth_getBlockByNumber", chainId);
      for (let scanned = 0; scanned < TRACE_RPC_PROBE_BLOCKS; scanned++) {
        const hashes = Array.isArray(block?.transactions)
          ? block.transactions.filter((hash: unknown) =>
              typeof hash === "string" && /^0x[0-9a-f]{64}$/i.test(hash),
            ).slice(0, TRACE_RPC_PROBE_TRANSACTIONS_PER_BLOCK)
          : [];
        for (const hash of hashes) {
          const parityResponse: any = await fetch.post(url, {
            jsonrpc: "2.0", id: 1, method: "trace_transaction", params: [hash],
          });
          if (parityResponse?.result == null && !parityResponse?.error) continue;
          const traces = Number(parityResponse?.error?.code) === -32601
            ? normalizeCallTracerResult(unwrapRpcResult(await fetch.post(url, {
                jsonrpc: "2.0", id: 1, method: "debug_traceTransaction",
                params: [hash, { tracer: "callTracer" }],
              }), "debug_traceTransaction", chainId))
            : normalizeParityTraces(unwrapRpcResult(
                parityResponse,
                "trace_transaction",
                chainId,
              ));
          if (traces.length === 0) continue;
          traceFingerprint(traces);
          return;
        }
        if (!block?.parentHash || scanned + 1 === TRACE_RPC_PROBE_BLOCKS) break;
        block = unwrapRpcResult(await fetch.post(url, {
          jsonrpc: "2.0", id: 1, method: "eth_getBlockByHash", params: [block.parentHash, false],
        }), "eth_getBlockByHash", chainId);
      }
      throw new Error(`Cannot verify trace_transaction support: no non-empty trace in ${TRACE_RPC_PROBE_BLOCKS} recent blocks`);
    } catch (error) {
      throw new Error(`Verification RPC chain=${chainId} provider=${new URL(url).hostname}: ${sanitizeRpcError(error, url)}`);
    }
  }));
};


export const getVerifiedBlockHash = async (chainId: number, block: number): Promise<string> => {
  const hashes = await Promise.all([...new Set(getChainRpcUrls(chainId))].map(async url => {
    const result = unwrapRpcResult(await fetch.post(url, { jsonrpc: "2.0", id: 1, method: "eth_getBlockByNumber",
      params: [decimalToHex(String(block)), false] }), "eth_getBlockByNumber", chainId);
    if (!/^0x[0-9a-f]{64}$/i.test(result?.hash || "") || BigInt(result.number) !== BigInt(block)) throw new Error("Invalid native scan block");
    return result.hash.toLowerCase();
  }));
  if (!hashes.length || hashes.some(hash => hash !== hashes[0])) throw new Error("Native scan RPC block disagreement");
  return hashes[0];
};

export const getVerifiedNativeLogs = async (chainId: number, from: number, to: number, address: string, topics: string[]): Promise<any[]> => {
  const responses = await Promise.all([...new Set(getChainRpcUrls(chainId))].map(async url => {
    const logs = unwrapRpcResult(await fetch.post(url, { jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [{
      fromBlock: decimalToHex(String(from)), toBlock: decimalToHex(String(to)), address: ensureHexPrefix(address), topics: [topics],
    }] }), "eth_getLogs", chainId);
    if (!Array.isArray(logs)) throw new Error("Invalid native scan logs");
    for (const log of logs) {
      if (log.removed || log.address?.toLowerCase() !== ensureHexPrefix(address).toLowerCase() ||
          !topics.map(t => t.toLowerCase()).includes(log.topics?.[0]?.toLowerCase()) ||
          !/^0x[0-9a-f]+$/i.test(log.blockNumber || "") || BigInt(log.blockNumber) < BigInt(from) || BigInt(log.blockNumber) > BigInt(to) ||
          !/^0x[0-9a-f]{64}$/i.test(log.blockHash || "") || !/^0x[0-9a-f]{64}$/i.test(log.transactionHash || "") ||
          !/^0x[0-9a-f]+$/i.test(log.logIndex || "")) throw new Error("Invalid native scan log evidence");
    }
    return logs;
  }));
  const fingerprint = (logs: any[]) => JSON.stringify(logs.map(l => JSON.stringify([
    l.address.toLowerCase(), BigInt(l.blockNumber).toString(), l.blockHash.toLowerCase(), l.transactionHash.toLowerCase(),
    BigInt(l.logIndex).toString(), l.topics.map((t: string) => t.toLowerCase()), l.data.toLowerCase(),
  ])).sort());
  if (!responses.length || responses.some(logs => fingerprint(logs) !== fingerprint(responses[0]))) throw new Error("Native scan RPC log disagreement");
  return responses[0];
};

export const getDepositAuditLogs = async (
  chainId: number,
  from: number,
  to: number,
  addresses: string[],
  topics: string[],
): Promise<any[]> => {
  const allowed = new Set(addresses.map((address) => ensureHexPrefix(address).toLowerCase()));
  const topicSet = new Set(topics.map((topic) => topic.toLowerCase()));
  const responses = await Promise.all([...new Set(getChainRpcUrls(chainId))].map(async (url) => {
    const logs = unwrapRpcResult(await fetch.post(url, { jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [{
      fromBlock: decimalToHex(String(from)), toBlock: decimalToHex(String(to)),
      address: addresses.map(ensureHexPrefix), topics: [topics],
    }] }), "eth_getLogs", chainId);
    if (!Array.isArray(logs)) throw new Error("Invalid deposit audit logs");
    for (const log of logs) {
      if (log.removed || !allowed.has(String(log.address || "").toLowerCase()) ||
          !topicSet.has(String(log.topics?.[0] || "").toLowerCase()) ||
          !/^0x[0-9a-f]+$/i.test(log.blockNumber || "") || BigInt(log.blockNumber) < BigInt(from) || BigInt(log.blockNumber) > BigInt(to) ||
          !/^0x[0-9a-f]{64}$/i.test(log.blockHash || "") || !/^0x[0-9a-f]{64}$/i.test(log.transactionHash || "") ||
          !/^0x[0-9a-f]+$/i.test(log.logIndex || "")) throw new Error("Invalid deposit audit log evidence");
    }
    return logs;
  }));
  const logsById = new Map<string, any>();
  const fingerprint = (log: any) => JSON.stringify([
    log.address.toLowerCase(), BigInt(log.blockNumber).toString(), log.blockHash.toLowerCase(), log.transactionHash.toLowerCase(),
    BigInt(log.logIndex).toString(), log.topics.map((topic: string) => topic.toLowerCase()), log.data.toLowerCase(),
  ]);
  for (const logs of responses) {
    for (const log of logs) {
      const id = `${log.transactionHash}:${BigInt(log.logIndex)}`.toLowerCase();
      const existing = logsById.get(id);
      if (existing && fingerprint(existing) !== fingerprint(log)) {
        throw new Error("Deposit audit RPC log disagreement");
      }
      logsById.set(id, log);
    }
  }
  return [...logsById.values()];
};
