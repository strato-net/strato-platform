const path = require("path");
const fs = require("fs");
require("dotenv").config();
require("dotenv").config({
  path: path.resolve(__dirname, "../../services/bridge/.env"),
});

const {
  getProfileFromArgv,
  applyEnvProfile,
} = require("./lib/envProfile");
const { getExternalBridgeNetwork } = require("./lib/externalBridgeNetworks");
const envProfile = applyEnvProfile(getProfileFromArgv(process.argv.slice(2)));
const { bootstrapAuthEnv } = require("./lib/bootstrapAuthEnv");
bootstrapAuthEnv();

const { ethers } = require("ethers");
const deployAuth = require(path.resolve(__dirname, "../../contracts/deploy/auth.js"));
const {
  CHAIN_CONFIG,
  normalizeAddress,
  getChainConfig,
  getRpcUrl,
  loadDepositRouterArtifact,
  encodeCall,
  proposeBatch,
  chunkArray,
  writeOutput,
  buildTransactionBuilderBatch,
  writeTransactionBuilderOutput,
} = require("./lib/depositRouterSafeOps");

const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";
const MAPPINGS_TABLE = "BlockApps-MercataBridge-mappings";
const CHAINS_TABLE = "BlockApps-MercataBridge-chains";
const TOKENS_TABLE = "BlockApps-Token";
const DEFAULT_BRIDGE_ADDRESS = "0x0000000000000000000000000000000000001008";
const ACTIVE_TOKEN_STATUS = 2;

function parseArgs() {
  const argv = process.argv.slice(2);
  const args = { apply: false };
  const allowedWithValue = new Set([
    "env",
    "chains",
    "router-address",
    "safe-address",
    "output-plan",
    "rollout-dir",
  ]);

  for (let i = 0; i < argv.length; i++) {
    const item = argv[i];
    if (item === "--apply") {
      args.apply = true;
      continue;
    }
    if (!item.startsWith("--")) continue;
    const key = item.slice(2);
    if (!allowedWithValue.has(key)) {
      throw new Error(`Unsupported option --${key}`);
    }
    const next = argv[i + 1];
    if (!next || next.startsWith("--")) {
      throw new Error(`Missing value for --${key}`);
    }
    args[key] = next;
    i++;
  }

  return args;
}

function parseChains(args) {
  const value = args.chains || envProfile.defaultChainsCsv;
  if (!value) return [];
  const chainIds = String(value)
    .split(",")
    .map((v) => {
      const raw = String(v || "").trim().toLowerCase();
      if (!raw) return NaN;
      try { return getExternalBridgeNetwork(raw).chainId; } catch { return NaN; }
    })
    .filter((v) => Number.isInteger(v) && CHAIN_CONFIG[v]);
  if (!chainIds.length) {
    throw new Error(`No valid chains in --chains ${String(value)}`);
  }
  return chainIds;
}

function normalizeHexAddress(value, { zeroIfEmpty = false } = {}) {
  if (value === null || value === undefined) return zeroIfEmpty ? ZERO_ADDRESS : "";
  const raw = String(value).trim().toLowerCase();
  if (!raw) return zeroIfEmpty ? ZERO_ADDRESS : "";
  const hex = raw.startsWith("0x") ? raw.slice(2) : raw;
  if (hex.length === 0) return zeroIfEmpty ? ZERO_ADDRESS : "";
  if (!/^[0-9a-f]{40}$/.test(hex)) return "";
  return `0x${hex}`;
}

function parseBool(value) {
  if (typeof value === "boolean") return value;
  if (typeof value === "number") return value !== 0;
  if (typeof value === "string") {
    const v = value.trim().toLowerCase();
    return v === "true" || v === "1";
  }
  return false;
}

function toBlockNumber(row) {
  return Number(row.block_number || row.blockNumber || 0);
}

function pairKey(chainId, externalToken) {
  return `${chainId}:${externalToken.toLowerCase()}`;
}

function routeKey(chainId, externalToken, targetStratoToken) {
  return `${chainId}:${externalToken.toLowerCase()}:${targetStratoToken.toLowerCase()}`;
}

async function cirrusSearch(nodeUrl, token, table, params) {
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) {
    if (value === undefined || value === null || value === "") continue;
    query.set(key, String(value));
  }

  const url = `${nodeUrl}/cirrus/search/${table}?${query.toString()}`;
  const response = await fetch(url, {
    method: "GET",
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/json",
      "Content-Type": "application/json",
    },
  });

  if (!response.ok) {
    const text = await response.text();
    throw new Error(`Cirrus query failed (${response.status}): ${text.slice(0, 300)}`);
  }

  const body = await response.json();
  return Array.isArray(body) ? body : [];
}

function isMissingRelationError(error) {
  const message = String(error?.message || "");
  return (
    message.includes("relation") &&
    message.includes("does not exist")
  );
}

async function getCirrusAccessToken() {
  const token = String(process.env.ACCESS_TOKEN || "").trim();
  if (token) return token;
  return deployAuth.getUserToken(
    process.env.GLOBAL_ADMIN_NAME,
    process.env.GLOBAL_ADMIN_PASSWORD,
  );
}

async function fetchBridgeMappingsFallback(nodeUrl, token, chains, bridgeAddressNo0x) {
  const chainCsv = chains.join(",");
  const assets = await cirrusSearch(nodeUrl, token, "BlockApps-MercataBridge-assets", {
    address: `eq.${bridgeAddressNo0x}`,
    key2: `in.(${chainCsv})`,
    select: "key,key2,value,block_number",
    order: "block_number.asc",
    limit: "20000",
  });

  let explicit = [];
  try {
    explicit = await cirrusSearch(nodeUrl, token, "BlockApps-MercataBridge-assetRouteEnabled", {
      address: `eq.${bridgeAddressNo0x}`,
      key2: `in.(${chainCsv})`,
      select: "key,key2,key3,value,block_number",
      order: "block_number.asc",
      limit: "20000",
    });
  } catch (error) {
    if (!isMissingRelationError(error)) throw error;
    explicit = [];
  }

  return [
    ...assets.map((row) => ({ ...row, collection_name: "assets" })),
    ...explicit.map((row) => ({ ...row, collection_name: "assetRouteEnabled" })),
  ];
}

function parseChainRowChainId(row) {
  return Number(row.key ?? row.key2 ?? row.value?.externalChainId ?? 0);
}

function parseChainRowDepositRouter(row) {
  return normalizeHexAddress(row.value?.depositRouter);
}

function parseChainRowSafeAddress(row) {
  const value = row.value || {};
  const candidates = [
    value.custody,
    value.safeAddress,
    value.safe,
    value.safeWallet,
    value.gnosisSafe,
    value.multisig,
  ];
  for (const candidate of candidates) {
    const normalized = normalizeHexAddress(candidate);
    if (normalized) return normalized;
  }
  return "";
}

async function fetchBridgeTopology(nodeUrl, token, chains) {
  const chainCsv = chains.join(",");
  const bridgeAddressFilter = DEFAULT_BRIDGE_ADDRESS.replace(/^0x/, "");

  let rows = [];
  try {
    rows = await cirrusSearch(nodeUrl, token, CHAINS_TABLE, {
      ...(bridgeAddressFilter ? { address: `eq.${bridgeAddressFilter}` } : {}),
      key: `in.(${chainCsv})`,
      select: "address,key,value,block_number",
      order: "block_number.asc",
      limit: "20000",
    });
  } catch (error) {
    if (!isMissingRelationError(error)) throw error;
    rows = await cirrusSearch(nodeUrl, token, MAPPINGS_TABLE, {
      ...(bridgeAddressFilter ? { address: `eq.${bridgeAddressFilter}` } : {}),
      collection_name: "eq.chains",
      key2: `in.(${chainCsv})`,
      select: "address,key,key2,value,block_number",
      order: "block_number.asc",
      limit: "20000",
    });
  }

  if (!rows.length) {
    throw new Error("No MercataBridge chain rows found in Cirrus for selected chains");
  }

  const resolvedBridgeAddress = DEFAULT_BRIDGE_ADDRESS;
  if (!resolvedBridgeAddress) {
    throw new Error("Could not resolve MercataBridge address from Cirrus");
  }

  const latestRouterByChain = new Map();
  const latestSafeByChain = new Map();
  for (const row of rows) {
    const addr = normalizeHexAddress(row.address);
    if (addr !== resolvedBridgeAddress) continue;
    const chainId = parseChainRowChainId(row);
    if (!chains.includes(chainId)) continue;

    const safeAddress = parseChainRowSafeAddress(row);
    if (safeAddress) {
      const blockNumber = toBlockNumber(row);
      const prev = latestSafeByChain.get(chainId);
      if (!prev || blockNumber >= prev.blockNumber) {
        latestSafeByChain.set(chainId, {
          chainId,
          safeAddress,
          blockNumber,
        });
      }
    }

    const router = parseChainRowDepositRouter(row);
    if (!router) continue;
    const blockNumber = toBlockNumber(row);
    const prev = latestRouterByChain.get(chainId);
    if (!prev || blockNumber >= prev.blockNumber) {
      latestRouterByChain.set(chainId, {
        chainId,
        depositRouter: router,
        blockNumber,
      });
    }
  }

  const missingRouters = chains.filter((chainId) => !latestRouterByChain.has(chainId));
  if (missingRouters.length) {
    throw new Error(
      `Missing depositRouter addresses in Cirrus for chain(s): ${missingRouters.join(", ")}`,
    );
  }

  const missingSafes = chains.filter((chainId) => !latestSafeByChain.has(chainId));
  if (missingSafes.length) {
    throw new Error(
      `Missing Safe addresses in Cirrus for chain(s): ${missingSafes.join(", ")}`,
    );
  }

  return {
    bridgeAddress: resolvedBridgeAddress,
    routersByChain: new Map(
      Array.from(latestRouterByChain.values()).map((item) => [
        item.chainId,
        item.depositRouter,
      ]),
    ),
    safesByChain: new Map(
      Array.from(latestSafeByChain.values()).map((item) => [
        item.chainId,
        item.safeAddress,
      ]),
    ),
  };
}

async function fetchBridgeMappings(nodeUrl, token, chains, bridgeAddress) {
  const chainCsv = chains.join(",");
  const bridgeAddressNo0x = normalizeHexAddress(bridgeAddress).replace(/^0x/, "");

  try {
    const rows = await cirrusSearch(nodeUrl, token, MAPPINGS_TABLE, {
      address: `eq.${bridgeAddressNo0x}`,
      collection_name: "in.(assets,assetRouteEnabled)",
      key2: `in.(${chainCsv})`,
      select: "collection_name,key,key2,key3,value,block_number",
      order: "block_number.asc",
      limit: "20000",
    });
    return rows;
  } catch (error) {
    if (!isMissingRelationError(error)) throw error;
    return fetchBridgeMappingsFallback(nodeUrl, token, chains, bridgeAddressNo0x);
  }
}

function buildSetterConfigFromMappings(rows, selectedChains) {
  const selected = new Set(selectedChains.map(Number));
  const latestAssetsByPair = new Map();
  const latestExplicitByRoute = new Map();

  for (const row of rows) {
    const collection = String(row.collection_name || "").trim();
    const chainId = Number(row.key2 ?? row.value?.externalChainId ?? 0);
    if (!selected.has(chainId)) continue;

    if (collection === "assets") {
      const externalToken =
        normalizeHexAddress(row.key, { zeroIfEmpty: true }) ||
        normalizeHexAddress(row.value?.externalToken, { zeroIfEmpty: true });
      const stratoToken = normalizeHexAddress(row.value?.stratoToken);
      if (!externalToken || !stratoToken) continue;

      const item = {
        chainId,
        externalToken,
        stratoToken,
        enabled: parseBool(row.value?.enabled),
        externalDecimals: String(row.value?.externalDecimals ?? ""),
        externalName: String(row.value?.externalName ?? "").trim(),
        externalSymbol: String(row.value?.externalSymbol ?? "").trim(),
        legacyStratoMaxPerWithdrawal: String(
          row.value?.maxPerWithdrawal ?? "",
        ),
        blockNumber: toBlockNumber(row),
      };

      const key = pairKey(chainId, externalToken);
      const prev = latestAssetsByPair.get(key);
      if (!prev || item.blockNumber >= prev.blockNumber) {
        latestAssetsByPair.set(key, item);
      }
      continue;
    }

    if (collection === "assetRouteEnabled") {
      const externalToken = normalizeHexAddress(row.key, { zeroIfEmpty: true });
      const targetStratoToken =
        normalizeHexAddress(row.key3) ||
        normalizeHexAddress(row.targetStratoToken) ||
        normalizeHexAddress(row.value?.targetStratoToken) ||
        normalizeHexAddress(row.value?.stratoToken);
      if (!externalToken || !targetStratoToken) continue;

      const mappingValue = row.mappingValue ?? row.value;
      const item = {
        chainId,
        externalToken,
        targetStratoToken,
        enabled: parseBool(mappingValue),
        blockNumber: toBlockNumber(row),
      };

      const key = routeKey(chainId, externalToken, targetStratoToken);
      const prev = latestExplicitByRoute.get(key);
      if (!prev || item.blockNumber >= prev.blockNumber) {
        latestExplicitByRoute.set(key, item);
      }
      continue;
    }
  }

  const routes = new Map();
  for (const asset of latestAssetsByPair.values()) {
    const key = routeKey(asset.chainId, asset.externalToken, asset.stratoToken);
    routes.set(key, {
      chainId: asset.chainId,
      externalToken: asset.externalToken,
      targetStratoToken: asset.stratoToken,
      enabled: asset.enabled,
      externalDecimals: asset.externalDecimals,
      externalName: asset.externalName,
      externalSymbol: asset.externalSymbol,
      legacyStratoMaxPerWithdrawal: asset.legacyStratoMaxPerWithdrawal,
    });
  }

  for (const explicitRoute of latestExplicitByRoute.values()) {
    const pKey = pairKey(explicitRoute.chainId, explicitRoute.externalToken);
    const asset = latestAssetsByPair.get(pKey);
    if (!asset) continue;
    const isDefaultRoute =
      asset.stratoToken.toLowerCase() ===
        explicitRoute.targetStratoToken.toLowerCase();

    const enabled = Boolean(asset.enabled) && (isDefaultRoute || Boolean(explicitRoute.enabled));
    const key = routeKey(
      explicitRoute.chainId,
      explicitRoute.externalToken,
      explicitRoute.targetStratoToken,
    );

    routes.set(key, {
      chainId: explicitRoute.chainId,
      externalToken: explicitRoute.externalToken,
      targetStratoToken: explicitRoute.targetStratoToken,
      enabled,
      externalDecimals: asset.externalDecimals,
      externalName: asset.externalName,
      externalSymbol: asset.externalSymbol,
      legacyStratoMaxPerWithdrawal: asset.legacyStratoMaxPerWithdrawal,
    });
  }

  const byChain = {};
  for (const chainId of selectedChains) {
    byChain[chainId] = {
      tokenUpdates: [],
    };
  }

  for (const route of routes.values()) {
    byChain[route.chainId].tokenUpdates.push({
      token: route.externalToken,
      target: route.targetStratoToken,
      minAmount: route.minAmount || 0,
      isPermitted: Boolean(route.enabled),
      externalDecimals: route.externalDecimals,
      externalName: route.externalName,
      externalSymbol: route.externalSymbol,
      legacyStratoMaxPerWithdrawal: route.legacyStratoMaxPerWithdrawal,
    });
  }

  for (const chainId of selectedChains) {
    byChain[chainId].tokenUpdates.sort((a, b) => {
      const tokenCmp = a.token.localeCompare(b.token);
      if (tokenCmp !== 0) return tokenCmp;
      return a.target.localeCompare(b.target);
    });
  }

  return byChain;
}

async function addStratoTokenStatuses(nodeUrl, token, configByChain) {
  const addresses = [
    ...new Set(
      Object.values(configByChain)
        .flatMap((chain) => chain.tokenUpdates)
        .map((route) => route.target.replace(/^0x/, "").toLowerCase()),
    ),
  ];
  if (!addresses.length) return;
  const rows = await cirrusSearch(nodeUrl, token, TOKENS_TABLE, {
    address: `in.(${addresses.join(",")})`,
    select: "address,status,_symbol",
    limit: String(addresses.length),
  });
  const statuses = new Map(
    rows.map((row) => [
      normalizeHexAddress(row.address),
      {
        status: Number(row.status),
        symbol: String(row._symbol || "").trim(),
      },
    ]),
  );
  const inactive = [];
  for (const chain of Object.values(configByChain)) {
    for (const route of chain.tokenUpdates) {
      const tokenState = statuses.get(normalizeHexAddress(route.target));
      route.stratoTokenStatus = tokenState?.status ?? null;
      if (route.stratoTokenStatus !== ACTIVE_TOKEN_STATUS) {
        inactive.push(
          `${route.target}${tokenState?.symbol ? ` (${tokenState.symbol})` : ""}: status=${
            route.stratoTokenStatus ?? "NOT_FOUND"
          }`,
        );
      }
    }
  }
  if (inactive.length) {
    throw new Error(
      `Enabled legacy routes reference inactive STRATO tokens: ${inactive.join(", ")}`,
    );
  }
}

function buildTransactions(proxyAddress, chainConfig, chunkSize) {
  const batches = chunkArray(chainConfig.tokenUpdates || [], chunkSize);

  return batches.map((rows) => ({
    to: ethers.getAddress(proxyAddress),
    value: "0",
    data: encodeCall("batchUpdateTokens", [
      rows.map((row) => ethers.getAddress(row.token)),
      rows.map((row) => row.minAmount),
      rows.map((row) => !!row.isPermitted),
      rows.map((row) => ethers.getAddress(row.target)),
    ]),
    operation: 0,
    meta: {
      method: "batchUpdateTokens",
      itemCount: rows.length,
      items: rows.map((row) => ({
        token: row.token,
        target: row.target,
        minAmount: row.minAmount,
        isPermitted: !!row.isPermitted,
        externalDecimals: row.externalDecimals,
        externalName: row.externalName,
        externalSymbol: row.externalSymbol,
        legacyStratoMaxPerWithdrawal: row.legacyStratoMaxPerWithdrawal,
        stratoTokenStatus: row.stratoTokenStatus,
      })),
    },
  }));
}

async function main() {
  const args = parseArgs();
  const chains = parseChains(args);
  if (!chains.length) throw new Error("No valid chains selected");
  if ((args["router-address"] || args["safe-address"]) && chains.length !== 1) {
    throw new Error("--router-address/--safe-address require exactly one chain");
  }
  if (Boolean(args["router-address"]) !== Boolean(args["safe-address"])) {
    throw new Error("--router-address and --safe-address must be provided together");
  }

  const apply = !!args.apply;
  const chunkSize = 20;
  const nodeUrl = process.env.NODE_URL;
  if (!nodeUrl) {
    throw new Error("NODE_URL missing after env profile application");
  }

  const token = await getCirrusAccessToken();
  const topology = await fetchBridgeTopology(
    nodeUrl,
    token,
    chains
  );
  const mappingRows = await fetchBridgeMappings(
    nodeUrl,
    token,
    chains,
    topology.bridgeAddress,
  );
  const configByChain = buildSetterConfigFromMappings(mappingRows, chains);
  await addStratoTokenStatuses(nodeUrl, token, configByChain);

  const summary = {
    env: envProfile.profile,
    nodeUrl,
    bridgeAddress: topology.bridgeAddress,
    safeSource: args["safe-address"] ? "argument" : "cirrus",
    routerSource: args["router-address"] ? "argument" : "cirrus",
    apply,
    chunkSize,
    chains,
    mappingRowCount: mappingRows.length,
    operations: [],
  };

  for (const chainId of chains) {
    const cfg = getChainConfig(chainId);
    const chainConfig = configByChain[chainId];
    if (!chainConfig) {
      throw new Error(`Missing route config for chain ${chainId}`);
    }

    const proxyAddress = normalizeAddress(
      args["router-address"] || topology.routersByChain.get(chainId),
    );
    if (!proxyAddress) throw new Error(`Missing proxy address for chain ${chainId}`);
    const safeAddress = normalizeAddress(
      args["safe-address"] || topology.safesByChain.get(chainId),
    );
    if (!safeAddress) throw new Error(`Missing Safe address for chain ${chainId}`);

    const artifact = loadDepositRouterArtifact();
    const provider = new ethers.JsonRpcProvider(getRpcUrl(chainId));
    const router = new ethers.Contract(proxyAddress, artifact.abi, provider);
    const owner = await router.owner();
    const ownerIsSafe = normalizeAddress(owner) === normalizeAddress(safeAddress);

    const existingMinByToken = new Map();
    const uniqueTokens = [
      ...new Set(chainConfig.tokenUpdates.map((row) => ethers.getAddress(row.token))),
    ];
    for (const tokenAddr of uniqueTokens) {
      const existingCfg = await router.tokenConfig(tokenAddr);
      existingMinByToken.set(tokenAddr.toLowerCase(), existingCfg.min.toString());
    }
    for (const row of chainConfig.tokenUpdates) {
      if (row.minAmount === undefined || row.minAmount === null || row.minAmount === 0) {
        const preserved = existingMinByToken.get(ethers.getAddress(row.token).toLowerCase());
        if (preserved !== undefined) {
          row.minAmount = preserved;
        }
      }
    }

    const txs = buildTransactions(proxyAddress, chainConfig, chunkSize);

    const chainResult = {
      chainId,
      chainName: cfg.name,
      proxyAddress,
      safeAddress,
      owner,
      ownerIsSafe,
      routeCount: chainConfig.tokenUpdates.length,
      queuedCallCount: txs.length,
      transactions: txs.map(({ meta, ...transaction }) => ({
        ...transaction,
        meta,
      })),
      transactionBuilderFiles: [],
      proposals: [],
      warning: ownerIsSafe ? null : "Proxy owner is not the Safe address",
    };
    txs.forEach((tx, index) => {
      const transaction = {
        to: tx.to,
        value: tx.value,
        data: tx.data,
        operation: tx.operation,
      };
      const transactionBuilder = buildTransactionBuilderBatch(
        chainId,
        safeAddress,
        [transaction],
        {
          name: `DepositRouter token batch ${index + 1} (${chainId})`,
          description: `${tx.meta.itemCount} token and route permission updates`,
        },
      );
      chainResult.transactionBuilderFiles.push(
        writeTransactionBuilderOutput(
          `deposit-router-setters-${chainId}-${index + 1}`,
          transactionBuilder,
        ),
      );
    });

    if (apply) {
      if (!ownerIsSafe) {
        throw new Error(
          `Chain ${chainId}: proxy owner (${owner}) is not Safe (${safeAddress}); cannot safely propose setter txs`,
        );
      }

      let nonceCursor = null;
      for (let i = 0; i < txs.length; i++) {
        const tx = txs[i];
        const proposal = await proposeBatch(
          chainId,
          [{
            to: tx.to,
            value: tx.value,
            data: tx.data,
            operation: tx.operation,
          }],
          {
            safeAddress,
            nonce: Number.isInteger(nonceCursor) ? nonceCursor : undefined,
          },
        );

        nonceCursor = proposal.nonce + 1;

        chainResult.proposals.push({
          batchIndex: i,
          txCount: 1,
          itemCount: tx.meta.itemCount,
          nonce: proposal.nonce,
          safeTxHash: proposal.safeTxHash,
        });
      }
    } else {
      chainResult.preview = txs.map((tx, idx) => ({
        batchIndex: idx,
        txCount: 1,
        itemCount: tx.meta.itemCount,
        calls: [tx.meta],
      }));
    }

    summary.operations.push(chainResult);
  }

  const outputPath = writeOutput("deposit-router-setters", summary);
  const rolloutPlanPath = args["output-plan"] ||
    (args["rollout-dir"] && path.join(args["rollout-dir"], "deposit-plan.json"));
  if (rolloutPlanPath) {
    const planPath = path.resolve(rolloutPlanPath);
    fs.mkdirSync(path.dirname(planPath), { recursive: true, mode: 0o700 });
    const temporaryPath = `${planPath}.${process.pid}.tmp`;
    fs.writeFileSync(temporaryPath, `${JSON.stringify(summary, null, 2)}\n`, { mode: 0o600 });
    fs.renameSync(temporaryPath, planPath);
    console.log(`Rollout: ${planPath}`);
  }
  console.log("=== DepositRouter Setter Queue Plan ===");
  console.log(JSON.stringify(summary, null, 2));
  console.log(`Output: ${outputPath}`);

  if (!apply) {
    console.log("Dry run only. Re-run with --apply to submit Safe proposals.");
  }
}

main().catch((error) => {
  console.error("depositRouterQueueSetters failed:", error.message);
  process.exit(1);
});
