import { StratoError } from "../../errors";
import type { WithdrawalCancellationStatus } from "@strato/shared-types";
import axios from "axios";
import type { BridgeProtocol, BridgeHistorySource } from "../../types/types";
import { buildFunctionTx } from "../../utils/txBuilder";
import { postAndWaitForTx } from "../../utils/txHelper";
import { strato, cirrus } from "../../utils/appApiHelper";
import { StratoPaths, constants, BRIDGE_REVIEW_ID_BATCH_SIZE } from "../../config/constants";
import { getRpcUpstream } from "../../config/rpc.config";
import { extractContractName, ensureHexPrefix } from "../../utils/utils";
import { getTokenMetadata } from "../helpers/cirrusHelpers";
import { 
  buildQueryParams, 
  sanitizeHistoryParams,
  BridgeMappingRow,
  NativeBridgeAssetRow,
  enrichTransactionData, 
  enrichAssetsWithTokenData,
  executeParallelQueries,
  parseBridgeRouteMappings,
  parseNativeBridgeAssets,
  parseNativeLockedBalances,
  parseNativeTokenBridgeConfigs,
  LEGACY_QUERY_CONFIGS,
  QUERY_CONFIGS 
} from "../helpers/bridge.helper";
import { NetworkConfig, BridgeToken, BridgeTransactionResponse, WithdrawalRequestParams, WithdrawalSummaryResponse, TransactionResponse, DepositAction, ExternalBridgeStatus } from "@strato/shared-types";
import { getCompletePriceMap } from "../helpers/oracle.helper";
import { getRebaseFactors } from "./oracle.service";
import { getPsmMintState, PsmMintState } from "./psm.service";
import { getSaveUsdstActionState, SaveUsdstActionState } from "./saveUsdst.service";
import { getConfigs as getMetalForgeConfigs, Config as MetalForgeConfig } from "./metalForge.service";
import { toUTCTime } from "../helpers/cirrusHelpers";

const {
  ExternalAssetBridge,
  StratoNativeBridge,
  StratoNativeCustodyVault,
  SaveUSDSTVault,
  Token,
  USDST,
} = constants;

const normalizeAddress = (value?: string): string =>
  (value || "").toLowerCase().replace(/^0x/, "");

export const getBridgeTransferContractName = (
  address: string,
  saveUsdstVault = constants.saveUsdstVault
): string =>
  normalizeAddress(address) === normalizeAddress(saveUsdstVault)
    ? extractContractName(SaveUSDSTVault)
    : extractContractName(Token);

const stripPagingParams = (
  params: Record<string, string | undefined>
): Record<string, string> =>
  Object.fromEntries(
    Object.entries(params).filter(
      ([key, value]) => value !== undefined && !["limit", "offset", "order", "select"].includes(key)
    )
  ) as Record<string, string>;

const applyPagination = (
  rows: any[],
  rawParams: Record<string, string | undefined>
) => {
  const order = rawParams.order || "block_timestamp.desc";
  const desc = order.endsWith(".desc");
  const sorted = [...rows].sort((a, b) => {
    const aTime = new Date(a.block_timestamp || 0).getTime();
    const bTime = new Date(b.block_timestamp || 0).getTime();
    return desc ? bTime - aTime : aTime - bTime;
  });
  const offset = Math.max(Number(rawParams.offset || 0), 0);
  const limit = rawParams.limit == null ? sorted.length : Math.max(Number(rawParams.limit), 0);
  return sorted.slice(offset, offset + limit);
};

const toLegacyStatusFilter = (statusFilter?: string): string | undefined =>
  statusFilter === "in.(1,2,3,10)"
    ? "in.(1,2)"
    : statusFilter === "in.(4,5,6,7)"
      ? "in.(3,4)"
      : statusFilter === "eq.4"
        ? "eq.3"
        : statusFilter === "eq.7"
          ? "eq.4"
          : statusFilter === "eq.3" ||
          statusFilter === "eq.5" ||
          statusFilter === "eq.8" ||
          statusFilter === "eq.6" ||
          statusFilter === "eq.9"
        ? "eq.-1"
        : statusFilter;

const nativeTransactionParams = (
  rawParams: Record<string, string | undefined>,
  userAddress: string | undefined,
  type: "withdrawal" | "deposit"
): Record<string, string> => {
  const params = stripPagingParams(rawParams);
  const chainFilter = type === "deposit" ? params.key : undefined;
  const statusFilter = params["value->>bridgeStatus"];
  delete params.key;
  delete params["value->>bridgeStatus"];
  const nativeStatusFilter = type === "deposit" && statusFilter === "eq.9" ? "eq.9"
    : type === "deposit" && statusFilter === "eq.8" ? "eq.7"
    : type === "deposit" && statusFilter === "eq.6" ? "eq.8"
    : type === "withdrawal" && statusFilter === "in.(1,2,3,10)" ? "in.(1,2,10)" : toLegacyStatusFilter(statusFilter);

  return {
    ...params,
    ...(chainFilter ? { "value->>externalChainId": chainFilter } : {}),
    ...(nativeStatusFilter
      ? { "value->>bridgeStatus": nativeStatusFilter }
      : {}),
    address: `eq.${constants.stratoNativeBridge}`,
    ...(userAddress && {
      [`value->>${type === "deposit" ? "stratoRecipient" : "stratoSender"}`]: `eq.${userAddress}`,
    }),
  };
};

const legacyTransactionParams = (
  rawParams: Record<string, string | undefined>,
  userAddress: string | undefined,
  type: "withdrawal" | "deposit"
): Record<string, string> => {
  const params = stripPagingParams(rawParams);
  const statusFilter = params["value->>bridgeStatus"];
  delete params["value->>bridgeStatus"];
  return {
    ...params,
    ...(toLegacyStatusFilter(statusFilter)
      ? { "value->>bridgeStatus": toLegacyStatusFilter(statusFilter)! }
      : {}),
    address: `eq.${constants.mercataBridge}`,
    ...(userAddress && {
      [`value->>${type === "deposit" ? "stratoRecipient" : "stratoSender"}`]:
        `eq.${userAddress}`,
    }),
  };
};

const normalizeNativeTransactions = (
  rows: any[],
  type: "withdrawal" | "deposit"
) => rows.map((row) => {
  const value = row?.value || {};
  if (type === "withdrawal") {
    return {
      withdrawalId: row.key,
      WithdrawalInfo: {
        ...value,
        bridgeStatus:
          String(value.bridgeStatus) === "3"
            ? "4"
            : String(value.bridgeStatus) === "4"
              ? "7"
              : String(value.bridgeStatus ?? "0"),
        externalToken: value.representationToken,
      },
      block_timestamp: row.block_timestamp,
      routeType: "native",
      bridgeSource: "native",
    };
  }

  return {
    depositId: row.key,
    externalChainId: value.externalChainId,
    externalTxHash: value.externalTxHash,
    DepositInfo: {
      ...value,
      bridgeStatus:
        String(value.bridgeStatus) === "3"
          ? "4"
          : String(value.bridgeStatus) === "4"
            ? "7"
            : String(value.bridgeStatus) === "7" ? "8"
              : String(value.bridgeStatus) === "8" ? "6" : String(value.bridgeStatus ?? "0"),
      externalToken: value.representationToken,
    },
    block_timestamp: row.block_timestamp,
    routeType: "native",
    bridgeSource: "native",
  };
});

const normalizeLegacyTransactions = (rows: any[]) =>
  rows.map((row) => {
    const infoKey = row.WithdrawalInfo ? "WithdrawalInfo" : "DepositInfo";
    const info = row[infoKey] || {};
    return {
      ...row,
      [infoKey]: {
        ...info,
        bridgeStatus:
          String(info.bridgeStatus) === "3"
            ? "4"
            : String(info.bridgeStatus) === "4"
              ? "7"
              : String(info.bridgeStatus ?? "0"),
      },
      routeType: "standard",
      bridgeSource: "legacy",
    };
  });

export const requestWithdrawal = async (
  accessToken: string,
  {
    routeType,
    externalChainId,
    externalRecipient,
    externalToken,
    stratoToken,
    stratoTokenAmount,
  }: WithdrawalRequestParams,
  userAddress: string,
  protocol: BridgeProtocol = "external"
): Promise<TransactionResponse> => {
  if (routeType === "native") {
    throw new Error("Use the native bridge withdrawal route for native requests");
  }

  const bridgeAddress = protocol === "legacy" ? constants.mercataBridge : constants.externalAssetBridge;
  const bridgeContract = protocol === "legacy" ? constants.MercataBridge : ExternalAssetBridge;
  const tx = await buildFunctionTx(
    [
      {
        contractName: extractContractName(Token),
        contractAddress: stratoToken,
        method: "approve",
        args: { spender: bridgeAddress, value: stratoTokenAmount },
      },
      {
        contractName: extractContractName(bridgeContract),
        contractAddress: bridgeAddress,
        method: "requestWithdrawal",
        args: {
          externalChainId,
          externalRecipient,
          externalToken,
          stratoToken,
          stratoTokenAmount,
        },
      },
    ],
    userAddress,
    accessToken
  );

  return await postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, tx)
  );
};

export const validateNativeWithdrawalRoute = (
  nativeRoute: BridgeToken | undefined,
  stratoTokenAmount: string
): void => {
  if (!nativeRoute || !nativeRoute.enabled) {
    throw new StratoError("Native bridge route is unavailable");
  }
  if (nativeRoute.withdrawalsPaused) {
    throw new StratoError("Native bridge withdrawals are paused");
  }
  if (nativeRoute.withdrawalsDisabled) {
    throw new StratoError("Native token withdrawals are disabled");
  }

  const requestedAmount = BigInt(stratoTokenAmount);
  const maxPerWithdrawal = BigInt(nativeRoute.maxPerWithdrawal || "0");
  if (maxPerWithdrawal > 0n && requestedAmount > maxPerWithdrawal) {
    throw new StratoError("Native withdrawal exceeds the per-withdrawal cap");
  }

  const maxOutstandingWithdrawal = BigInt(nativeRoute.maxOutstandingWithdrawal || "0");
  const remainingOutstandingWithdrawal = BigInt(
    nativeRoute.remainingOutstandingWithdrawal || "0"
  );
  if (
    maxOutstandingWithdrawal > 0n
    && requestedAmount > remainingOutstandingWithdrawal
  ) {
    throw new StratoError("Native withdrawal exceeds the remaining aggregate capacity");
  }
};

export const requestNativeWithdrawal = async (
  accessToken: string,
  {
    externalChainId,
    externalRecipient,
    stratoToken,
    stratoTokenAmount,
  }: WithdrawalRequestParams,
  userAddress: string,
  protocol: BridgeProtocol = "external"
): Promise<TransactionResponse> => {
  if (!constants.stratoNativeBridge) {
    throw new Error("STRATO_NATIVE_BRIDGE is not configured");
  }
  if (!constants.stratoNativeCustodyVault) {
    throw new Error("STRATO_NATIVE_CUSTODY_VAULT is not configured");
  }

  const nativeRoute = (await getBridgeableTokens(accessToken, externalChainId, protocol)).find(
    (token) =>
      token.routeType === "native"
      && token.stratoToken.toLowerCase().replace(/^0x/, "")
        === stratoToken.toLowerCase().replace(/^0x/, "")
  );
  validateNativeWithdrawalRoute(nativeRoute, stratoTokenAmount);

  const tx = await buildFunctionTx(
    [
      {
        contractName: getBridgeTransferContractName(stratoToken),
        contractAddress: stratoToken,
        method: "approve",
        args: {
          spender: constants.stratoNativeCustodyVault,
          value: stratoTokenAmount,
        },
      },
      {
        contractName: extractContractName(StratoNativeBridge),
        contractAddress: constants.stratoNativeBridge,
        method: "requestWithdrawal",
        args: {
          externalChainId,
          externalRecipient,
          stratoToken,
          stratoTokenAmount,
        },
      },
    ],
    userAddress,
    accessToken
  );

  return await postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, tx)
  );
};

export const getBridgeTransactions = async (
  accessToken: string,
  type: 'withdrawal' | 'deposit',
  userAddress: string | undefined,
  requestParams: Record<string, string | undefined> = {},
  source: BridgeHistorySource = "all"
): Promise<BridgeTransactionResponse> => {
  const rawParams = sanitizeHistoryParams(requestParams);
  const config = QUERY_CONFIGS[type];
  const isDeposit = type === "deposit";
  const offset = Math.max(Number(rawParams.offset || 0), 0);
  const limit = rawParams.limit == null ? undefined : Math.max(Number(rawParams.limit), 0);
  const sourcePageParams = {
    order: rawParams.order || "block_timestamp.desc",
    limit: String(Math.min(limit != null ? offset + limit : Infinity, constants.BRIDGE_HISTORY_MAX_DEPTH)),
  };
  const queryParams = buildQueryParams(stripPagingParams(rawParams), userAddress, [], type);

  const dataParams = {
    select: config.selectFields,
    ...queryParams,
    ...sourcePageParams
  };
  const nativeParams = nativeTransactionParams(rawParams, userAddress, type);
  const legacyParams = legacyTransactionParams(rawParams, userAddress, type);
  // Status 6 means quarantined only in the legacy deposit history scope.
  if (isDeposit && source === "legacy" && rawParams["value->>bridgeStatus"] === "eq.6") {
    legacyParams["value->>bridgeStatus"] = "eq.6";
  }
  const legacyConfig = LEGACY_QUERY_CONFIGS[type];

  const [standardResponse, legacyResponse, nativeResponse, nativeCountResponse] = await Promise.all([
    source !== "legacy" ? executeParallelQueries(
      accessToken,
      config,
      dataParams,
      { ...queryParams, select: config.countField }
    ) : Promise.resolve({ results: [], totalCount: 0 }),
    source !== "external" && constants.mercataBridge
      ? executeParallelQueries(
          accessToken,
          legacyConfig,
          {
            select: legacyConfig.selectFields,
            ...legacyParams,
            ...sourcePageParams,
          },
          { ...legacyParams, select: legacyConfig.countField }
        )
      : Promise.resolve({ results: [], totalCount: 0 }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-${type === "withdrawal" ? "withdrawals" : "deposits"}`, {
          params: {
            select: "key,value,block_timestamp",
            ...nativeParams,
            ...sourcePageParams,
          }
        })
      : Promise.resolve({ data: [] }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-${type === "withdrawal" ? "withdrawals" : "deposits"}`, {
          params: {
            select: "count()",
            ...nativeParams,
          }
        })
      : Promise.resolve({ data: [] }),
  ]);

  const nativeRows = Array.isArray(nativeResponse.data)
    ? normalizeNativeTransactions(nativeResponse.data, type)
    : [];
  const standardRows = standardResponse.results.map((row: any) => ({
    ...row,
    routeType: "standard",
    bridgeSource: "external",
  }));
  const legacyRows = normalizeLegacyTransactions(legacyResponse.results);
  const mergedResults = [...standardRows, ...legacyRows, ...nativeRows];
  const allResults = isDeposit ? applyPagination(mergedResults, rawParams) : mergedResults;
  const nativeCount = Number(nativeCountResponse.data?.[0]?.count || 0);
  const totalCount = Number(standardResponse.totalCount || 0) +
      Number(legacyResponse.totalCount || 0) +
      nativeCount;

  if (!allResults.length) {
    return { data: [], totalCount };
  }

  const page = isDeposit ? allResults : applyPagination(allResults, rawParams);
  if (isDeposit) {
    for (const bridgeSource of ["external", "native"] as const) {
      const refunded = page.filter(row => row.bridgeSource === bridgeSource && String(row.DepositInfo?.bridgeStatus ?? row.DepositInfo?.status) === "6");
      for (let offset = 0; offset < refunded.length; offset += BRIDGE_REVIEW_ID_BATCH_SIZE) {
        const batch = refunded.slice(offset, offset + BRIDGE_REVIEW_ID_BATCH_SIZE);
        const external = bridgeSource === "external";
        const { data } = await cirrus.get(accessToken, `/${external ? ExternalAssetBridge : StratoNativeBridge}-depositRefundTransactions`, { params: {
          address: `eq.${external ? constants.externalAssetBridge : constants.stratoNativeBridge}`,
          select: external ? "key,key2,key3,value" : "key,value",
          ...(external ? { or: `(${batch.map(row => `and(key.eq.${row.externalChainId},key2.eq.${normalizeAddress(row.depositRouter)},key3.eq.${row.depositId})`).join(",")})` }
            : { key: `in.(${batch.map(row => row.depositId).join(",")})` }),
        } });
        for (const row of batch) {
          const match = data.find((entry: any) => external
            ? String(entry.key) === String(row.externalChainId) && normalizeAddress(entry.key2) === normalizeAddress(row.depositRouter) && String(entry.key3) === String(row.depositId)
            : String(entry.key) === String(row.depositId));
          if (/^(0x)?[0-9a-f]{64}$/i.test(match?.value || "")) row.refundTxHash = ensureHexPrefix(match.value);
        }
      }
    }
  }
  const enrichedData = await enrichTransactionData(accessToken, page, type, source);
  return { data: enrichedData, totalCount };
};

export const getBridgeableTokens = async (accessToken: string, chainId?: string, protocol: BridgeProtocol = "external"): Promise<BridgeToken[]> => {
  const legacy = protocol === "legacy";
  const standardParams: Record<string, string> = legacy ? {
    select: "collection_name,externalToken:key->>key,externalChainId:key->>key2,targetStratoToken:key->>key3,mappingValue:value",
    collection_name: "in.(assets,assetRouteEnabled)",
    address: `eq.${constants.mercataBridge}`,
  } : {
    select: "externalToken:key,externalChainId:key2,targetStratoToken:key3,mappingValue:value",
    address: `eq.${constants.externalAssetBridge}`
  };
  if (chainId) standardParams[legacy ? "key->>key2" : "key2"] = `eq.${chainId}`;

  const nativeParams: Record<string, string> = {
    address: `eq.${constants.stratoNativeBridge}`,
    select: "key,key2,value",
  };
  if (chainId) nativeParams["key2"] = `eq.${chainId}`;

  const [
    standardResponse,
    nativeResponse,
    nativeBridgeResponse,
    nativeTokenConfigResponse,
    nativeLockedBalanceResponse,
    routeRebaseResponse,
    depositActionResponse,
    nativeAutoRouteResponse,
    routeMinimumResponse,
    nativeMinimumResponse,
  ] = await Promise.all([
    cirrus.get(accessToken, legacy ? "/mapping" : `/${ExternalAssetBridge}-routes`, { params: standardParams }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-assets`, { params: nativeParams })
      : Promise.resolve({ data: [] }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}`, {
          params: {
            address: `eq.${constants.stratoNativeBridge}`,
            select: "depositsPaused,withdrawalsPaused",
            limit: "1",
          }
        })
      : Promise.resolve({ data: [] }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-tokenBridgeConfigs`, {
          params: {
            address: `eq.${constants.stratoNativeBridge}`,
            select: "key,value",
          }
        })
      : Promise.resolve({ data: [] }),
    constants.stratoNativeCustodyVault
      ? cirrus.get(accessToken, `/${StratoNativeCustodyVault}-lockedBalance`, {
          params: {
            address: `eq.${constants.stratoNativeCustodyVault}`,
            select: "key,lockedBalance:value::text",
          }
        })
      : Promise.resolve({ data: [] }),
    legacy ? Promise.resolve({ data: [] }) : cirrus.get(
      accessToken,
      `/${ExternalAssetBridge}-routeRebaseRequired`,
      {
        params: {
          address: `eq.${constants.externalAssetBridge}`,
          select: "key,key2,key3,value",
        },
      }
    ),
    legacy ? Promise.resolve({ data: [] }) : cirrus.get(
      accessToken,
      `/${ExternalAssetBridge}-depositActionConfigs`,
      {
        params: {
          address: `eq.${constants.externalAssetBridge}`,
          select: "key,key2,key3,value",
          ...(chainId ? { key2: `eq.${chainId}` } : {}),
        },
      }
    ),
    !legacy && constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-autoRouteEnabled`, {
          params: {
            address: `eq.${constants.stratoNativeBridge}`,
            select: "key,key2,value",
            ...(chainId ? { key2: `eq.${chainId}` } : {}),
          },
        })
      : Promise.resolve({ data: [] }),
    // The minimum mappings exist only once the bridges are upgraded; until then there is no minimum
    legacy ? Promise.resolve({ data: [] }) : cirrus.get(
      accessToken,
      `/${ExternalAssetBridge}-routeMinPerWithdrawal`,
      {
        params: {
          address: `eq.${constants.externalAssetBridge}`,
          select: "key,key2,key3,value::text",
          ...(chainId ? { key2: `eq.${chainId}` } : {}),
        },
      }
    ).catch(() => ({ data: [] })),
    !legacy && constants.stratoNativeBridge
      ? cirrus.get(accessToken, `/${StratoNativeBridge}-minPerWithdrawal`, {
          params: {
            address: `eq.${constants.stratoNativeBridge}`,
            select: "key,key2,value::text",
            ...(chainId ? { key2: `eq.${chainId}` } : {}),
          },
        }).catch(() => ({ data: [] }))
      : Promise.resolve({ data: [] }),
  ]);

  const standardRoutes = Array.isArray(standardResponse.data)
    ? parseBridgeRouteMappings(standardResponse.data as BridgeMappingRow[])
    : [];
  const nativeBridgeState = Array.isArray(nativeBridgeResponse.data)
    ? nativeBridgeResponse.data[0]
    : undefined;
  const nativeTokenConfigs = Array.isArray(nativeTokenConfigResponse.data)
    ? parseNativeTokenBridgeConfigs(nativeTokenConfigResponse.data as NativeBridgeAssetRow[])
    : new Map();
  const nativeLockedBalances = Array.isArray(nativeLockedBalanceResponse.data)
    ? parseNativeLockedBalances(nativeLockedBalanceResponse.data as NativeBridgeAssetRow[])
    : new Map();
  const nativeRoutes = Array.isArray(nativeResponse.data)
    ? parseNativeBridgeAssets(nativeResponse.data as NativeBridgeAssetRow[], {
        depositsPaused: nativeBridgeState?.depositsPaused === true,
        withdrawalsPaused: nativeBridgeState?.withdrawalsPaused === true,
      }, nativeTokenConfigs, nativeLockedBalances)
    : [];
  const routes = [...standardRoutes, ...nativeRoutes];
  if (!routes.length) return [];

  const tokenAddressSet = new Set<string>();
  for (const { AssetInfo } of routes) {
    const token = AssetInfo?.stratoToken;
    if (!token) continue;
    const lower = token.toLowerCase();
    tokenAddressSet.add(lower.startsWith("0x") ? lower.slice(2) : lower);
  }
  const [tokenMap, rebaseFactorMap] = await Promise.all([
    getTokenMetadata(accessToken, [...tokenAddressSet]),
    getRebaseFactors(accessToken),
  ]);

  const activeRoutes = routes.filter(({ AssetInfo }) =>
    tokenMap.get(AssetInfo.stratoToken.toLowerCase().replace(/^0x/, ""))?.status === "2"
  );
  const tokens = enrichAssetsWithTokenData(activeRoutes, tokenMap);
  const rebasingRoutes = new Set(
    (routeRebaseResponse.data || [])
      .filter(
        ({ value }: { value: unknown }) =>
          value === true || String(value).toLowerCase() === "true"
      )
      .map(
        ({ key, key2, key3 }: { key: string; key2: string; key3: string }) =>
          depositActionRouteKey(key, String(key2), key3)
      )
  );
  const autoRouteConfigs = new Map<string, boolean>(
    (depositActionResponse.data || []).map(
      ({ key, key2, key3, value }: { key: string; key2: string; key3: string; value: unknown }) =>
        [depositActionRouteKey(key, String(key2), key3), parseDepositActionFlags(value).autoRoute]
    )
  );
  const nativeAutoRoutes = new Map<string, boolean>(
    (nativeAutoRouteResponse.data || []).map(
      ({ key, key2, value }: { key: string; key2: string; value: unknown }) =>
        [
          `${normalizeCatalogAddress(key)}:${key2}`,
          value === true || String(value).toLowerCase() === "true",
        ]
    )
  );
  const routeMinimums = new Map<string, string>(
    (routeMinimumResponse.data || []).map(
      ({ key, key2, key3, value }: { key: string; key2: string; key3: string; value: string }) =>
        [depositActionRouteKey(key, String(key2), key3), String(value)]
    )
  );
  const nativeMinimums = new Map<string, string>(
    (nativeMinimumResponse.data || []).map(
      ({ key, key2, value }: { key: string; key2: string; value: string }) =>
        [`${normalizeCatalogAddress(key)}:${key2}`, String(value)]
    )
  );
  for (const token of tokens) {
    const factor = rebaseFactorMap.get(token.stratoToken.toLowerCase().replace(/^0x/, ''));
    // Rebasing is EAB-only: a Native route never takes a factor, even if its tuple matches an EAB entry.
    const requiresRebase =
      token.routeType === "standard" && (legacy ||
      rebasingRoutes.has(
        depositActionRouteKey(
          token.externalToken,
          String(token.externalChainId),
          token.stratoToken
        )
      ));
    if (!legacy && token.routeType === "standard") token.rebaseRequired = requiresRebase;
    if (requiresRebase && factor) token.rebaseFactor = factor;
    if (!legacy) {
      token.autoRouteEnabled = token.routeType === "native"
        ? nativeAutoRoutes.get(`${normalizeCatalogAddress(token.stratoToken)}:${token.externalChainId}`) === true
        : autoRouteConfigs.get(
            depositActionRouteKey(token.externalToken, String(token.externalChainId), token.stratoToken)
          ) === true;
      token.minPerWithdrawal = (token.routeType === "native"
        ? nativeMinimums.get(`${normalizeCatalogAddress(token.stratoToken)}:${token.externalChainId}`)
        : routeMinimums.get(
            depositActionRouteKey(token.externalToken, String(token.externalChainId), token.stratoToken)
          )) || "0";
    }
  }
  return tokens;
};

export const getNetworkConfigs = async (accessToken: string, protocol: BridgeProtocol = "external"): Promise<NetworkConfig[]> => {
  const legacy = protocol === "legacy";
  const { data } = await cirrus.get(accessToken, `/${legacy ? constants.MercataBridge : ExternalAssetBridge}-chains`, {
    params: {
      select: "externalChainId:key,ChainInfo:value",
      "value->>enabled": "eq.true",
      address: `eq.${legacy ? constants.mercataBridge : constants.externalAssetBridge}`
    }
  });
  return data.map((c: any) => {
    if (c.ChainInfo.depositRouter) c.ChainInfo.depositRouter = ensureHexPrefix(c.ChainInfo.depositRouter);
    if (c.ChainInfo.vault) c.ChainInfo.vault = ensureHexPrefix(c.ChainInfo.vault);
    return { externalChainId: c.externalChainId, chainInfo: c.ChainInfo };
  });
};

export const getWithdrawalSummary = async (
  accessToken: string,
  userAddress: string,
  source: BridgeHistorySource = "all"
): Promise<WithdrawalSummaryResponse> => {
  const routes = await getBridgeableTokens(accessToken, undefined, source === "legacy" ? "legacy" : "external");
  const stratoTokens = [...new Set(routes.map((route) => normalizeAddress(route.stratoToken)).filter(Boolean))];
  const thirtyDaysAgoUTC = toUTCTime(new Date(Date.now() - 30 * 24 * 60 * 60 * 1000));
  const saveUsdstVaultAddress = normalizeAddress(constants.saveUsdstVault);

  const nativeWithdrawalsTable = `/${StratoNativeBridge}-withdrawals`;
  const [
    balances,
    saveUsdstBalances,
    prices,
    pending,
    legacyPending,
    legacyCompleted,
    completed,
    nativePending,
    nativeCompleted,
  ] = await Promise.all([
    stratoTokens.length > 0
      ? cirrus.get(accessToken, `/${Token}-_balances`, {
          params: {
            select: "address,balance:value::text",
            key: `eq.${userAddress}`,
            address: `in.(${stratoTokens.join(",")})`
          }
        })
      : Promise.resolve({ data: [] }),
    saveUsdstVaultAddress
      && stratoTokens.some((token) => normalizeAddress(token) === saveUsdstVaultAddress)
      ? cirrus.get(accessToken, `/${SaveUSDSTVault}-_balances`, {
          params: {
            select: "address,balance:value::text",
            key: `eq.${userAddress}`,
            address: `eq.${saveUsdstVaultAddress}`,
          }
        })
      : Promise.resolve({ data: [] }),
    getCompletePriceMap(accessToken),
    source !== "legacy" ? cirrus.get(accessToken, `/${ExternalAssetBridge}-withdrawals`, {
      params: {
        select: "value->>stratoToken,value->>stratoTokenAmount",
        address: `eq.${constants.externalAssetBridge}`,
        "value->>stratoSender": `eq.${userAddress}`,
        "value->>status": "in.(1,2,3)"
      }
    }) : Promise.resolve({ data: [] }),
    source !== "external" ? cirrus.get(accessToken, `/${constants.MercataBridge}-withdrawals`, {
      params: {
        select: "value->>stratoToken,value->>stratoTokenAmount",
        address: `eq.${constants.mercataBridge}`,
        "value->>stratoSender": `eq.${userAddress}`,
        "value->>bridgeStatus": "in.(1,2)"
      }
    }) : Promise.resolve({ data: [] }),
    source !== "external" ? cirrus.get(accessToken, `/${constants.MercataBridge}-withdrawals`, {
      params: {
        select: "value->>stratoToken,value->>stratoTokenAmount",
        address: `eq.${constants.mercataBridge}`,
        "value->>stratoSender": `eq.${userAddress}`,
        "value->>bridgeStatus": "eq.3",
        block_timestamp: `gte.${thirtyDaysAgoUTC}`
      }
    }) : Promise.resolve({ data: [] }),
    source !== "legacy" ? cirrus.get(accessToken, `/${ExternalAssetBridge}-withdrawals`, {
      params: {
        select: "value->>stratoToken,value->>stratoTokenAmount",
        address: `eq.${constants.externalAssetBridge}`,
        "value->>stratoSender": `eq.${userAddress}`,
        "value->>status": "eq.4",
        block_timestamp: `gte.${thirtyDaysAgoUTC}`
      }
    }) : Promise.resolve({ data: [] }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, nativeWithdrawalsTable, {
          params: {
            select: "value->>stratoToken,value->>stratoTokenAmount",
            address: `eq.${constants.stratoNativeBridge}`,
            "value->>stratoSender": `eq.${userAddress}`,
            "value->>bridgeStatus": `in.(1,2,${ExternalBridgeStatus.CANCELLATION_PENDING})`
          }
        })
      : Promise.resolve({ data: [] }),
    constants.stratoNativeBridge
      ? cirrus.get(accessToken, nativeWithdrawalsTable, {
          params: {
            select: "value->>stratoToken,value->>stratoTokenAmount",
            address: `eq.${constants.stratoNativeBridge}`,
            "value->>stratoSender": `eq.${userAddress}`,
            "value->>bridgeStatus": "eq.3",
            block_timestamp: `gte.${thirtyDaysAgoUTC}`
          }
        })
      : Promise.resolve({ data: [] })
  ]);

  const tokenDecimals = new Map(routes.map(route => [normalizeAddress(route.stratoToken), route.stratoTokenDecimals ?? 18]));
  const withdrawals = [...(pending.data || []), ...(legacyPending.data || []), ...(nativePending.data || []),
    ...(completed.data || []), ...(legacyCompleted.data || []), ...(nativeCompleted.data || [])];
  const missingTokens = [...new Set<string>(withdrawals.map(row => normalizeAddress(row.stratoToken))
    .filter(address => address && !tokenDecimals.has(address)))];
  const historicalMetadata = await getTokenMetadata(accessToken, missingTokens);
  for (const address of missingTokens) {
    const metadata = historicalMetadata.get(address) as { decimals?: number } | undefined;
    if (!metadata) throw new Error(`Withdrawal token metadata unavailable: ${address}`);
    tokenDecimals.set(address, metadata.decimals ?? 18);
  }
  const tokenScales = new Map<string, bigint>();
  for (const [address, decimals] of tokenDecimals) {
    const value = Number(decimals);
    if (!Number.isInteger(value) || value < 0 || value > 77) throw new Error(`Invalid token decimals: ${address}`);
    tokenScales.set(address, 10n ** BigInt(value));
  }

  let availableUSD = 0n;
  for (const b of [...(balances.data || []), ...(saveUsdstBalances.data || [])]) {
    const balance = BigInt(b.balance || "0");
    const price = BigInt(prices.get(b.address) || "0");
    if (balance > 0n && price > 0n) {
      availableUSD += (balance * price) / tokenScales.get(normalizeAddress(b.address))!;
    }
  }

  let pendingUSD = 0n;
  for (const p of [
    ...(pending.data || []),
    ...(legacyPending.data || []),
    ...(nativePending.data || []),
  ]) {
    if (!p.stratoToken || !p.stratoTokenAmount) continue;
    const amount = BigInt(p.stratoTokenAmount || "0");
    const price = BigInt(prices.get(p.stratoToken) || "0");
    if (amount > 0n && price > 0n) {
      pendingUSD += (amount * price) / tokenScales.get(normalizeAddress(p.stratoToken))!;
    }
  }

  let withdrawnUSD = 0n;
  for (const w of [
    ...(completed.data || []),
    ...(legacyCompleted.data || []),
    ...(nativeCompleted.data || []),
  ]) {
    if (!w.stratoToken || !w.stratoTokenAmount) continue;
    const amount = BigInt(w.stratoTokenAmount || "0");
    const price = BigInt(prices.get(w.stratoToken) || "0");
    if (amount > 0n && price > 0n) {
      withdrawnUSD += (amount * price) / tokenScales.get(normalizeAddress(w.stratoToken))!;
    }
  }
  
  return {
    totalWithdrawn30d: withdrawnUSD.toString(),
    pendingWithdrawals: pendingUSD.toString(),
    availableToWithdraw: availableUSD.toString()
  };
};

const DEPOSIT_ROUTER_VERSION_SELECTOR = "0x54fd4d50";
const MIN_LEGACY_ACTION_ROUTER_MAJOR = 3;
const MIN_EXTERNAL_ACTION_ROUTER_MAJOR = 1;
const normalizeCatalogAddress = (value: string | undefined): string =>
  (value || "").toLowerCase().replace(/^0x/, "");
const depositActionRouteKey = (
  externalToken: string | undefined,
  externalChainId: string,
  targetStratoToken: string | undefined
): string => [
  normalizeCatalogAddress(externalToken),
  externalChainId,
  normalizeCatalogAddress(targetStratoToken),
].join(":");
const parseDepositActionFlags = (
  value: unknown
): { autoForge: boolean; autoSave: boolean; autoRoute: boolean } => {
  let parsed = value;
  if (typeof value === "string") {
    try {
      parsed = JSON.parse(value);
    } catch {
      parsed = {};
    }
  }
  const flags = parsed && typeof parsed === "object" ? parsed as Record<string, unknown> : {};
  return {
    autoForge: flags.autoForge === true || String(flags.autoForge).toLowerCase() === "true",
    autoSave: flags.autoSave === true || String(flags.autoSave).toLowerCase() === "true",
    autoRoute: flags.autoRoute === true || String(flags.autoRoute).toLowerCase() === "true",
  };
};

export const isAutoRouteEnabled = async (
  accessToken: string,
  externalToken: string,
  externalChainId: string,
  targetStratoToken: string
): Promise<boolean> => {
  const { data } = await cirrus.get(
    accessToken,
    `/${ExternalAssetBridge}-depositActionConfigs`,
    {
      params: {
        address: `eq.${constants.externalAssetBridge}`,
        key: `eq.${normalizeCatalogAddress(externalToken)}`,
        key2: `eq.${externalChainId}`,
        key3: `eq.${normalizeCatalogAddress(targetStratoToken)}`,
        select: "value",
        limit: "1",
      },
    }
  );
  return parseDepositActionFlags(data?.[0]?.value).autoRoute;
};

const decodeAbiString = (value: unknown): string => {
  if (typeof value !== "string" || !value.startsWith("0x")) return "";
  const data = value.slice(2);
  if (data.length < 128) return "";

  try {
    const offset = Number(BigInt(`0x${data.slice(0, 64)}`)) * 2;
    const length = Number(BigInt(`0x${data.slice(offset, offset + 64)}`)) * 2;
    return Buffer.from(data.slice(offset + 64, offset + 64 + length), "hex").toString("utf8");
  } catch {
    return "";
  }
};

export const getDepositRouterVersion = async (
  chainId: string,
  depositRouter: string
): Promise<string | null> => {
  const { upstream, fallback } = getRpcUpstream(chainId);
  for (const rpcUrl of [...new Set([upstream, fallback].filter(Boolean))] as string[]) {
    try {
      const { data } = await axios.post(
        rpcUrl,
        {
          jsonrpc: "2.0",
          method: "eth_call",
          params: [{
            to: ensureHexPrefix(depositRouter),
            data: DEPOSIT_ROUTER_VERSION_SELECTOR,
          }, "latest"],
          id: 1,
        },
        { timeout: 10_000 }
      );
      if (data?.error) continue;
      const version = decodeAbiString(data?.result);
      if (version) return version;
    } catch {
      continue;
    }
  }
  return null;
};

export const getDepositRouterMajor = async (
  chainId: string,
  depositRouter: string
): Promise<number | null> => {
  const version = await getDepositRouterVersion(chainId, depositRouter);
  if (!version) return null;
  const major = Number(version.split(".")[0]);
  return Number.isInteger(major) ? major : null;
};

export const buildDepositActionCatalog = ({
  routes,
  actionChainIds,
  psmState,
  saveState,
  forgeConfigs,
  bridgeActionRoutes,
  protocol = "external",
  bridgeActionConfig,
}: {
  routes: BridgeToken[];
  actionChainIds: Set<string>;
  psmState: PsmMintState | null;
  saveState: SaveUsdstActionState | null;
  forgeConfigs: MetalForgeConfig;
  bridgeActionRoutes: Map<string, { autoForge: boolean; autoSave: boolean; autoRoute?: boolean }>;
  protocol?: BridgeProtocol;
  bridgeActionConfig?: { directMintPsm?: string; saveUsdstVault?: string };
}): DepositAction[] => {
  if (!actionChainIds.size) return [];

  const usdst = normalizeCatalogAddress(USDST);
  const psmReady = Boolean(
    psmState &&
    !psmState.mintPaused &&
    psmState.mintableToken === usdst &&
    (protocol !== "legacy" || normalizeCatalogAddress(bridgeActionConfig?.directMintPsm) === normalizeCatalogAddress(constants.directMintPsm))
  );
  const sources = new Map<string, {
    address: string;
    forgeChainIds: Set<string>;
    saveChainIds: Set<string>;
    psmFeeBps: string;
  }>();

  for (const route of routes) {
    const chainId = String(route.externalChainId);
    if (
      route.routeType !== "standard" ||
      !route.enabled ||
      route.depositsEnabled === false ||
      !actionChainIds.has(chainId)
    ) continue;

    const address = normalizeCatalogAddress(route.stratoToken);
    const mintConfig = psmState?.mintConfigs.get(address);
    if (address !== usdst && (!psmReady || !mintConfig?.isEnabled)) continue;
    const actionConfig = bridgeActionRoutes.get(
      depositActionRouteKey(route.externalToken, chainId, route.stratoToken)
    );
    if (!actionConfig || (protocol === "legacy" ? !actionConfig.autoForge && !actionConfig.autoSave : !actionConfig.autoRoute)) continue;

    const source = sources.get(address) || {
      address: route.stratoToken,
      forgeChainIds: new Set<string>(),
      saveChainIds: new Set<string>(),
      psmFeeBps: address === usdst ? "0" : mintConfig!.feeBps,
    };
    if (protocol !== "legacy" || actionConfig.autoForge) source.forgeChainIds.add(chainId);
    if (protocol !== "legacy" || actionConfig.autoSave) source.saveChainIds.add(chainId);
    sources.set(address, source);
  }

  const actions: DepositAction[] = [];
  const saveEnabled = Boolean(
    saveState &&
    !saveState.paused &&
    normalizeCatalogAddress(saveState.assetAddress) === usdst &&
    (protocol !== "legacy" || normalizeCatalogAddress(bridgeActionConfig?.saveUsdstVault) === normalizeCatalogAddress(saveState.vaultAddress))
  );
  const forgeEnabled = forgeConfigs.payTokens.some(
    ({ address }) => normalizeCatalogAddress(address) === usdst
  );
  const enabledMetals = forgeEnabled
    ? forgeConfigs.metals.filter(
        (metal) =>
          metal.isEnabled &&
          BigInt(metal.price || "0") > 0n &&
          BigInt(metal.totalMinted || "0") < BigInt(metal.mintCap || "0")
      )
    : [];

  for (const source of sources.values()) {
    const common = {
      payToken: source.address,
      minimumRouterMajorVersion: protocol === "legacy"
        ? MIN_LEGACY_ACTION_ROUTER_MAJOR
        : MIN_EXTERNAL_ACTION_ROUTER_MAJOR,
      psmFeeBps: source.psmFeeBps,
    };

    if (saveEnabled && saveState && source.saveChainIds.size) {
      actions.push({
        id: `save-${source.address}`,
        action: protocol === "legacy" ? 3 : 4,
        stratoToken: saveState.vaultAddress,
        stratoTokenName: "Save USDST",
        stratoTokenSymbol: saveState.shareSymbol,
        oraclePrice: saveState.projectedExchangeRate,
        externalChainIds: [...source.saveChainIds],
        ...common,
      });
    }

    for (const metal of source.forgeChainIds.size ? enabledMetals : []) {
      actions.push({
        id: `forge-${source.address}-${metal.address}`,
        action: protocol === "legacy" ? 2 : 4,
        stratoToken: metal.address,
        stratoTokenName: metal.name,
        stratoTokenSymbol: metal.symbol,
        stratoTokenImage: metal.imageUrl,
        oraclePrice: metal.price,
        feeBps: metal.feeBps,
        externalChainIds: [...source.forgeChainIds],
        ...common,
      });
    }
  }

  return actions;
};

export const getDepositActions = async (accessToken: string, protocol: BridgeProtocol = "external"): Promise<DepositAction[]> => {
  const legacy = protocol === "legacy";
  const [
    routes,
    networks,
    psmState,
    saveState,
    forgeConfigs,
    bridgeActionRouteRows,
    bridgeActionConfig,
  ] = await Promise.all([
    getBridgeableTokens(accessToken, undefined, protocol),
    getNetworkConfigs(accessToken, protocol),
    constants.directMintPsm ? getPsmMintState(accessToken) : Promise.resolve(null),
    constants.saveUsdstVault ? getSaveUsdstActionState(accessToken) : Promise.resolve(null),
    constants.metalForge ? getMetalForgeConfigs(accessToken) : Promise.resolve({ metals: [], payTokens: [] }),
    cirrus.get(accessToken, legacy ? "/mapping" : `/${ExternalAssetBridge}-depositActionConfigs`, {
      params: legacy ? {
        address: `eq.${constants.mercataBridge}`,
        collection_name: "eq.depositActionConfigs",
        select: "externalToken:key->>key,externalChainId:key->>key2,targetStratoToken:key->>key3,value",
      } : {
        address: `eq.${constants.externalAssetBridge}`,
        select: "externalToken:key,externalChainId:key2,targetStratoToken:key3,value",
      },
    }).then(({ data }) => data || []),
    legacy ? cirrus.get(accessToken, "/storage", {
      params: {
        address: `eq.${constants.mercataBridge}`,
        select: "data->>directMintPsm,data->>saveUsdstVault",
        limit: "1",
      },
    }).then(({ data }) => data?.[0] || {}) : Promise.resolve(undefined),
  ]);

  const bridgeActionRoutes = new Map<string, { autoForge: boolean; autoSave: boolean; autoRoute: boolean }>(
    bridgeActionRouteRows.map((row: any) => [
      depositActionRouteKey(row.externalToken, String(row.externalChainId), row.targetStratoToken),
      parseDepositActionFlags(row.value),
    ])
  );
  const routerMajors = await Promise.all(
    networks.map(async ({ externalChainId, chainInfo }) => ({
      chainId: String(externalChainId),
      major: chainInfo.depositRouter
        ? await getDepositRouterMajor(String(externalChainId), chainInfo.depositRouter)
        : null,
    }))
  );
  const actionChainIds = new Set(
    routerMajors
      .filter(({ major }) => major != null && major >= (
        legacy ? MIN_LEGACY_ACTION_ROUTER_MAJOR : MIN_EXTERNAL_ACTION_ROUTER_MAJOR
      ))
      .map(({ chainId }) => chainId)
  );
  return buildDepositActionCatalog({
    routes,
    actionChainIds,
    psmState,
    saveState,
    forgeConfigs,
    bridgeActionRoutes,
    protocol,
    bridgeActionConfig,
  });
};

export const getWithdrawalCancellation = async (accessToken: string, source: string, withdrawalId: string, userAddress: string): Promise<WithdrawalCancellationStatus> => {
  if (!["external", "native"].includes(source) || !/^[1-9][0-9]*$/.test(withdrawalId) || !/^(0x)?[a-f0-9]{40}$/i.test(userAddress || "")) {
    throw new StratoError("Invalid withdrawal cancellation request", 400);
  }
  const native = source === "native";
  const address = native ? constants.stratoNativeBridge : constants.externalAssetBridge;
  if (!address) throw new StratoError("Bridge is unavailable", 409);
  const [record, policy] = await Promise.all([
    cirrus.get(accessToken, "/mapping", { params: { address: `eq.${address}`, collection_name: "eq.withdrawals", "key->>key": `eq.${withdrawalId}`, select: "value" } }),
    cirrus.get(accessToken, "/storage", { params: { address: `eq.${address}`, select: "data" } }),
  ]);
  const w = record.data?.[0]?.value;
  if (!w || normalizeAddress(w.stratoSender) !== normalizeAddress(userAddress)) throw new StratoError("Withdrawal not found for this account", 404);
  const delay = policy.data?.[0]?.data?.WITHDRAWAL_ABORT_DELAY;
  if (!/^\d+$/.test(String(delay ?? "")) || !/^\d+$/.test(String(w.requestedAt ?? ""))) throw new StratoError("Cancellation timing is unavailable; retry after indexing recovers", 503);
  let availableAt = BigInt(w.requestedAt) + BigInt(delay);
  const status = String(native ? w.bridgeStatus : w.status);
  const requestOnly = native && status === "2";
  let cancelable = status === "1" || requestOnly;
  if (!native && status === "2") {
    const { data } = await cirrus.get(accessToken, "/mapping", { params: { address: `eq.${address}`, collection_name: "eq.withdrawalManualReviews", "key->>key": `eq.${withdrawalId}`, select: "value" } });
    const deadline = data?.[0]?.value?.approvalDeadline;
    if (!/^[1-9][0-9]*$/.test(String(deadline ?? ""))) throw new StratoError("Review expiry is unavailable", 503);
    availableAt = availableAt > BigInt(deadline) ? availableAt : BigInt(deadline) + 1n;
    cancelable = true;
  }
  const eligible = cancelable && BigInt(Math.floor(Date.now() / 1000)) >= availableAt;
  return { eligible, requestOnly, availableAt: availableAt.toString(), message: requestOnly
    ? "We’ll cancel your withdrawal if it hasn’t completed and return your tokens to STRATO. A transaction fee applies."
    : eligible
    ? "Your tokens will return to your STRATO wallet. A transaction fee applies."
    : cancelable ? "Cancelation becomes available after the waiting period and any active review expire."
    : "This withdrawal has entered processing or is already closed. Any required cancelation must complete the bridge review process." };
};

export const cancelUserWithdrawal = async (accessToken: string, source: string, withdrawalId: string, userAddress: string): Promise<TransactionResponse> => {
  const status = await getWithdrawalCancellation(accessToken, source, withdrawalId, userAddress);
  if (!status.eligible) throw new StratoError(status.message, 409);
  const native = source === "native";
  const tx = await buildFunctionTx([{ contractName: extractContractName(native ? StratoNativeBridge : ExternalAssetBridge),
    contractAddress: native ? constants.stratoNativeBridge : constants.externalAssetBridge,
    method: native ? status.requestOnly ? "requestUserWithdrawalCancellation" : "abortWithdrawal" : "cancelWithdrawal", args: native ? { id: withdrawalId } : { withdrawalId } }], userAddress, accessToken);
  return postAndWaitForTx(accessToken, () => strato.post(accessToken, StratoPaths.transactionParallel, tx));
};
