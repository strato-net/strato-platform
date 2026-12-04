import { cirrus } from "../../utils/appApiHelper";
import { constants, EVENT_ENRICHMENT_HASH_BATCH_SIZE, EVENT_ENRICHMENT_PAGE_SIZE } from "../../config/constants";
import { getInternalAddresses } from "../../config/config";
import type {
  EventData,
  EventResponse,
  ContractInfoResponse,
} from "@strato/shared-types";
import { applyDepositActionOutcomes } from "../helpers/events.helper";

const normalizeAddress = (address: unknown): string =>
  String(address || "").toLowerCase().replace(/^0x/, "");

const canonicalBridgeAddress = (contractName: string): string | undefined => {
  const configured = contractName === "ExternalAssetBridge"
    ? constants.externalAssetBridge
    : contractName === "StratoNativeBridge"
      ? constants.stratoNativeBridge
      : undefined;
  return configured ? normalizeAddress(configured) : undefined;
};

const isCanonicalDepositCompletion = (event: any): boolean => {
  const completion =
    (event.contract_name === "ExternalAssetBridge" && event.event_name === "DepositCompleted") ||
    (event.contract_name === "StratoNativeBridge" && event.event_name === "NativeDepositCompleted");
  const canonical = canonicalBridgeAddress(event.contract_name);
  return completion && !!canonical && normalizeAddress(event.address) === canonical;
};

const enrichRoutedDepositEvents = async (
  accessToken: string,
  events: any[]
): Promise<void> => {
  const routedDepositTxHashes = events
    .filter(
      (event) =>
        isCanonicalDepositCompletion(event) && event.transaction_hash
    )
    .map((event) => event.transaction_hash);
  if (routedDepositTxHashes.length === 0) return;

  const hashes = [...new Set<string>(routedDepositTxHashes)];
  const routedEvents: any[] = [];
  const identities = new Set<string>();
  const identity = (event: any): string => [event.address?.toLowerCase().replace(/^0x/, ""),
    event.transaction_hash?.toLowerCase().replace(/^0x/, ""), event.event_name, event.event_index].join(":");
  for (let start = 0; start < hashes.length; start += EVENT_ENRICHMENT_HASH_BATCH_SIZE) {
    for (let offset = 0; ;) {
      const { data } = await cirrus.get(accessToken, `/${constants.Event}`, {
        params: {
          address: `in.(${[constants.externalAssetBridge, constants.stratoNativeBridge].filter(Boolean).map(address => address.toLowerCase().replace(/^0x/, "")).join(",")})`,
          event_name: "in.(AutoRouted,DepositActionFallback,DepositCompleted,NativeDepositCompleted)",
          transaction_hash: `in.(${hashes.slice(start, start + EVENT_ENRICHMENT_HASH_BATCH_SIZE).join(",")})`,
          select: "address,event_index,transaction_hash,event_name,attributes",
          order: "id.asc", limit: EVENT_ENRICHMENT_PAGE_SIZE, offset,
        },
      });
      if (!Array.isArray(data)) throw new Error("Deposit attribution events unavailable; retry enrichment");
      if (!data.length) break;
      for (const event of data) {
        const key = identity(event);
        if (identities.has(key)) throw new Error("Duplicate deposit attribution event; pagination is inconsistent");
        identities.add(key);
        routedEvents.push(event);
      }
      offset += data.length;
    }
  }
  for (const event of events) {
    if (isCanonicalDepositCompletion(event) && !identities.has(identity(event))) {
      throw new Error("Deposit completion missing from attribution events; retry enrichment");
    }
  }
  applyDepositActionOutcomes(events, routedEvents || []);
};

// Without a limit Cirrus returns up to its max-rows (POSTGREST_MAX_ROWS)
export const clampEventsLimit = (limit: unknown): number =>
  Math.max(
    1,
    Math.min(
      constants.EVENTS_MAX_LIMIT,
      parseInt(String(limit), 10) || constants.EVENTS_DEFAULT_LIMIT
    )
  );

// count=false skips the count, which scans every matching event: a caller
// that pages through the events needs the total once
export const getEvents = async (
  accessToken: string,
  { count, ...query }: Record<string, string> = {}
): Promise<EventResponse> => {
  const storageSelect = "storage!inner(contract!inner(contract_name))";
  const params = {
    ...query,
    limit: clampEventsLimit(query.limit).toString(),
    order: query.order || "block_timestamp.desc",
    select: `*,${storageSelect}`,
  };

  const hasStorageFilter = !!query["storage.contract.contract_name"];
  const { limit, offset, order, ...countQuery } = query;
  const countParams = {
    ...countQuery,
    select: hasStorageFilter ? `${storageSelect},count()` : "count()",
  };

  const [countResponse, eventsResponse] = await Promise.all([
    count === "false"
      ? undefined
      : cirrus.get(accessToken, `/${constants.Event}`, {
          params: countParams,
        }),
    cirrus.get(accessToken, `/${constants.Event}`, { params }),
  ]);

  const total = countResponse?.data?.[0]?.count || 0;
  const data = eventsResponse.data;

  const events = (data || []).map((event: any) => {
    const { storage, ...eventWithoutStorage } = event;
    return {
      ...eventWithoutStorage,
      contract_name: event.storage?.contract?.[0]?.contract_name || "",
    };
  });
  await enrichRoutedDepositEvents(accessToken, events);

  return {
    events,
    total: total,
  };
};

export const getContractInfo = async (
  accessToken: string
): Promise<ContractInfoResponse> => {
  const contracts = new Map<string, Set<string>>();

  const { data } = await cirrus.get(accessToken, `/${constants.Event}`, {
    params: {
      select:
        "event_name,event_name.count(),storage!inner(contract!inner(contract_name))",
      "storage.contract.contract_name": "neq.Proxy",
    },
  });

  (data as EventData[])?.forEach((event) => {
    if (!event?.event_name || !event?.storage?.contract?.[0]?.contract_name)
      return;

    if (!contracts.has(event.storage.contract?.[0]?.contract_name)) {
      contracts.set(event.storage.contract?.[0]?.contract_name, new Set());
    }
    contracts
      .get(event.storage.contract?.[0]?.contract_name)!
      .add(event.event_name);
  });

  return {
    contracts: Array.from(contracts.entries())
      .map(([name, events]) => ({
        name,
        events: [...events].sort(),
      }))
      .sort((a, b) => a.name.localeCompare(b.name)),
  };
};

export interface FilterConfig {
  type: "single" | "or";
  attribute?: string;
  attributes?: string[];
  /** Event attribute names to check against the protocol address list for exclusion */
  excludeProtocolAddresses?: string[];
}

export interface ActivityTypePair {
  contract_name: string;
  event_name: string;
  filterConfig?: FilterConfig;
}

/**
 * Helper function to get time range filter for PostgREST
 */
const getTimeRangeFilter = (timeRange?: string): Record<string, string> => {
  if (!timeRange || timeRange === 'all') {
    return {};
  }

  const now = new Date();
  let startDate: Date;

  switch (timeRange) {
    case 'today':
      startDate = new Date(now);
      startDate.setDate(now.getDate() - 1);
      break;
    case 'week':
      startDate = new Date(now);
      startDate.setDate(now.getDate() - 7);
      break;
    case 'month':
      startDate = new Date(now);
      startDate.setMonth(now.getMonth() - 1);
      break;
    default:
      return {};
  }

  // Format as ISO string for PostgREST
  const isoString = startDate.toISOString();
  return {
    "block_timestamp": `gte.${isoString}`,
  };
};

/**
 * Build attribute filters for a set of activity type pairs for a given user address.
 * Returns deduplicated PostgREST filter conditions.
 */
const buildAttributeFilters = (pairs: ActivityTypePair[], userAddress: string): string[] => {
  const filters: string[] = [];
  for (const pair of pairs) {
    if (!pair.filterConfig) {
      throw new Error(`No filter config provided for activity type: ${pair.contract_name}:${pair.event_name}`);
    }
    if (pair.filterConfig.type === "single") {
      if (!pair.filterConfig.attribute) {
        throw new Error(`Single filter requires attribute for ${pair.contract_name}:${pair.event_name}`);
      }
      filters.push(`attributes->>${pair.filterConfig.attribute}.eq.${userAddress}`);
    } else {
      const attributes = pair.filterConfig.attributes || [];
      if (attributes.length === 0) {
        throw new Error(`OR filter requires attributes for ${pair.contract_name}:${pair.event_name}`);
      }
      for (const attr of attributes) {
        filters.push(`attributes->>${attr}.eq.${userAddress}`);
      }
    }
  }
  return [...new Set(filters)];
};

export const getActivitiesByTypes = async (
  accessToken: string,
  activityTypePairs: ActivityTypePair[],
  userAddress: string | undefined,
  limit: number,
  offset: number,
  timeRange?: string
): Promise<EventResponse> => {
  const storageSelect = "storage!inner(contract!inner(contract_name))";
  if (activityTypePairs.length === 0) {
    return { events: [], total: 0 };
  }

  const timeFilter = getTimeRangeFilter(timeRange);

  // Group pairs by contract_name to avoid cross-product from independent in() lists.
  // Each group gets its own query with exact contract_name + event_name filtering.
  const groups = new Map<string, ActivityTypePair[]>();
  for (const pair of activityTypePairs) {
    if (!pair.contract_name || !pair.event_name) continue;
    const existing = groups.get(pair.contract_name);
    if (existing) {
      existing.push(pair);
    } else {
      groups.set(pair.contract_name, [pair]);
    }
  }

  if (groups.size === 0) {
    return { events: [], total: 0 };
  }

  // Sub-split groups by filter config so each activity keeps its exact My Activity filter.
  const groupEntries: [string, ActivityTypePair[]][] = [];
  for (const [contractName, pairs] of groups) {
    const byFilterConfig = new Map<string, ActivityTypePair[]>();
    for (const pair of pairs) {
      const key = JSON.stringify({
        type: pair.filterConfig?.type || "",
        attribute: pair.filterConfig?.attribute || "",
        attributes: [...(pair.filterConfig?.attributes || [])].sort(),
        excludeProtocolAddresses: [...(pair.filterConfig?.excludeProtocolAddresses || [])].sort(),
      });
      const existing = byFilterConfig.get(key);
      if (existing) existing.push(pair);
      else byFilterConfig.set(key, [pair]);
    }
    for (const subPairs of byFilterConfig.values()) {
      if (["ExternalAssetBridge", "StratoNativeBridge"].includes(contractName) &&
          !canonicalBridgeAddress(contractName)) continue;
      groupEntries.push([contractName, subPairs]);
    }
  }

  const fetchLimit = limit + offset;

  // Exclude internal transfers involving protocol contracts.
  // Activity types opt in via excludeProtocolAddresses in their filterConfig.
  const internalAddrList = (await getInternalAddresses()).join(",");

  const applyFilters = (
    pairs: ActivityTypePair[],
    params: Record<string, string>
  ) => {
    if ((constants.externalAssetBridge || constants.stratoNativeBridge) && pairs.some((pair) =>
      pair.contract_name === "TokenRouter" && pair.event_name === "RouteExecuted"
    )) {
      const bridges = [constants.externalAssetBridge, constants.stratoNativeBridge].filter(Boolean)
        .map(address => address.toLowerCase().replace(/^0x/, ""));
      // Bridge routes are represented by the enriched DepositCompleted activity.
      params.and = `(${bridges.map(bridge => `or(event_name.neq.RouteExecuted,attributes->>caller.neq.${bridge})`).join(",")})`;
    }
    if (internalAddrList) {
      for (const pair of pairs) {
        const attrs = pair.filterConfig?.excludeProtocolAddresses;
        if (attrs) {
          for (const attr of attrs) {
            params[`attributes->>${attr}`] = `not.in.(${internalAddrList})`;
          }
        }
      }
    }
    // Filter by user address for My Activity
    if (userAddress) {
      const attrFilters = buildAttributeFilters(pairs, userAddress);
      if (attrFilters.length > 0) {
        params.or = `(${attrFilters.join(",")})`;
      }
    }
  };

  const countPromises = groupEntries.map(([contractName, pairs]) => {
    const eventNames = pairs.map(p => p.event_name);
    const countParams: Record<string, string> = {
      select: `${storageSelect},count()`,
      "storage.contract.contract_name": `eq.${contractName}`,
      event_name: eventNames.length === 1
        ? `eq.${eventNames[0]}`
        : `in.(${eventNames.join(",")})`,
      ...timeFilter,
    };
    const canonical = canonicalBridgeAddress(contractName);
    if (canonical) countParams.address = `eq.${canonical}`;
    applyFilters(pairs, countParams);
    return cirrus.get(accessToken, `/${constants.Event}`, { params: countParams });
  });

  const dataPromises = groupEntries.map(([contractName, pairs]) => {
    const eventNames = pairs.map(p => p.event_name);
    const params: Record<string, string> = {
      order: "block_timestamp.desc,id.desc",
      select: `*,${storageSelect}`,
      limit: fetchLimit.toString(),
      offset: "0",
      "storage.contract.contract_name": `eq.${contractName}`,
      event_name: eventNames.length === 1
        ? `eq.${eventNames[0]}`
        : `in.(${eventNames.join(",")})`,
      ...timeFilter,
    };
    const canonical = canonicalBridgeAddress(contractName);
    if (canonical) params.address = `eq.${canonical}`;
    applyFilters(pairs, params);
    return cirrus.get(accessToken, `/${constants.Event}`, { params });
  });

  // Run all queries in parallel
  const allResults = await Promise.all([...countPromises, ...dataPromises]);
  const countResults = allResults.slice(0, groupEntries.length);
  const dataResults = allResults.slice(groupEntries.length);

  // Sum counts across groups for exact total
  const total = countResults.reduce((sum, res) => {
    return sum + (res.data || []).reduce((s: number, row: any) => {
      return s + (Number(row?.count) || 0);
    }, 0);
  }, 0);

  // Merge all data results and extract contract_name from storage relationship
  const allEvents = dataResults.flatMap(res =>
    (res.data || []).map((event: any) => {
      const { storage, ...eventWithoutStorage } = event;
      return {
        ...eventWithoutStorage,
        contract_name: event.storage?.contract?.[0]?.contract_name || "",
      };
    })
  );

  // Sort merged results by (block_timestamp desc, id desc) to match DB ordering
  allEvents.sort((a, b) => {
    const tsCompare = (b.block_timestamp || "").localeCompare(a.block_timestamp || "");
    if (tsCompare !== 0) return tsCompare;
    return (Number(b.id) || 0) - (Number(a.id) || 0);
  });

  // Apply global pagination: slice [offset, offset + limit]
  const events = allEvents.slice(offset, offset + limit);
  await enrichRoutedDepositEvents(accessToken, events);

  return { events, total };
};
