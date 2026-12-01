import { cirrus } from "../../infra/http/api";
import {
  ProtocolEvent,
  CirrusEvent,
  EventCursor,
  PositionActivityRoutes,
  PositionEventSource,
} from "../../shared/types";
import { logInfo } from "../../infra/observability/logger";
import { config } from "../../infra/config/runtimeConfig";
import { CIRRUS_PAGE_SIZE } from "../../infra/config/constants";
import { blockTrackingService } from "../../infra/state/blockTracking.repo";
import {
  buildFilter,
  parseJson,
  readAllPages,
  sortEventsByBlock,
  ZERO_ADDRESS,
} from "./eventRecord.mapper";
import {
  loadAttributeMapping,
  extractAmountFromAttributes,
  splitAddressesAndEvents,
  AttributeMapping,
} from "./activity.mapper";
import {
  makeEventPairKey,
  parseActionableEventsForActivities,
} from "./actionableEvents.parser";
import {
  isPositionActivityType,
  reassembleStructArrayRows,
  shouldTrackActivity,
} from "./mappingRow.parser";
import {
  addPositionActivityRoute,
  mapPositionSourceEvent,
  mapShareTransferEvent,
} from "./positionEvent.adapter";

const STRATO_PREFIX = "BlockApps-";

const getAllRows = <T = any>(
  path: string,
  params: Record<string, any>,
  lastEventId: number
): Promise<T[]> =>
  readAllPages<T>(
    (paging) => cirrus.get(path, { params: { ...params, ...paging } }),
    CIRRUS_PAGE_SIZE,
    lastEventId
  );

// The id of the newest event, where every event read of a cycle stops. The
// event tables of single contracts are views of `event` and carry its ids.
const getLastEventId = async (): Promise<number | undefined> => {
  const data = await cirrus.get("/event", {
    params: {
      select: "id",
      order: "block_timestamp.desc,id.desc",
      limit: 1,
    },
  });
  return Array.isArray(data) ? data[0]?.id : undefined;
};

const queryRegularEvents = async (
  eventAddresses: string[],
  eventEventNames: string[],
  cursor: EventCursor,
  mapping: AttributeMapping,
  validPairs: ValidEventPairs,
  lastEventId: number
): Promise<ProtocolEvent[]> => {
  if (eventAddresses.length === 0 || eventEventNames.length === 0) {
    return [];
  }

  const params: Record<string, any> = {
    address: buildFilter(eventAddresses),
    event_name: buildFilter(eventEventNames),
    block_timestamp: `gte.${cursor.block_timestamp}`,
    select:
      "id,address,block_number,event_name,attributes,event_index,transaction_sender,block_timestamp",
  };

  const data = await getAllRows<CirrusEvent>("/event", params, lastEventId);
  if (!data.length) {
    return [];
  }

  const results = await Promise.all(
    data.map(async (item) => {
      const blockNumber = Number(item.block_number);
      const eventIndex = Number(item.event_index);

      if (
        blockNumber < cursor.blockNumber ||
        (blockNumber === cursor.blockNumber && eventIndex <= cursor.eventIndex)
      ) {
        return null;
      }

      const pairKey = makeEventPairKey(item.address, item.event_name);
      if (!validPairs.has(pairKey)) {
        return null;
      }

      const attributes = parseJson(item.attributes);
      const amount = await extractAmountFromAttributes(
        attributes,
        item.address,
        item.event_name,
        mapping,
        item.block_timestamp
      );

      if (amount === null) return null;

      const userAttr = mapping[item.address]?.[item.event_name]?.user;
      const user = userAttr ? (attributes[userAttr] || item.transaction_sender) : item.transaction_sender;

      return {
        address: item.address,
        event_name: item.event_name,
        block_number: blockNumber,
        block_timestamp: item.block_timestamp,
        event_index: eventIndex,
        transaction_sender: user,
        amount,
      } as ProtocolEvent;
    })
  );

  return results.filter((event): event is ProtocolEvent => event !== null);
};

export type ValidEventPairs = Set<string>;

export const getEventQueryParams = async (): Promise<{
  contractAddresses: string[];
  eventNames: string[];
  cursor: EventCursor;
  validPairs: ValidEventPairs;
  positionActivityRoutes: PositionActivityRoutes;
}> => {
  // Each activity is spread over several /mapping rows: the struct row holds
  // the scalar fields (emissionRate, sourceContract, ...) and each
  // actionableEvents element lives in its own row, so fetch the whole
  // collection and reassemble before filtering by activity type and emission.
  const activitiesData = await cirrus.get("/mapping", {
    params: {
      address: `eq.${config.rewards.address}`,
      collection_name: `eq.activities`,
      select: "key,value",
    },
  });

  const contractAddresses = new Set<string>();
  const eventNames = new Set<string>();
  const validPairs: ValidEventPairs = new Set<string>();
  const positionActivityRoutes: PositionActivityRoutes = new Map();

  const activities = reassembleStructArrayRows(
    Array.isArray(activitiesData) ? activitiesData : []
  );

  for (const item of activities.values()) {
    if (
      !shouldTrackActivity(item.activityType, item.emissionRate) ||
      !item.sourceContract ||
      !item.actionableEvents
    ) {
      continue;
    }

    const actionableEventsArray = parseActionableEventsForActivities(
      item.actionableEvents
    );

    for (const evt of actionableEventsArray) {
      if (evt?.eventName) {
        if (isPositionActivityType(item.activityType)) {
          const action = addPositionActivityRoute(
            positionActivityRoutes,
            item.sourceContract,
            evt.eventName,
            evt.actionType
          );
          // Share transfers are relayed through batchHandleTransfer, not the regular event query
          if (action === "Transfer") continue;
        }

        contractAddresses.add(item.sourceContract);
        eventNames.add(evt.eventName);
        validPairs.add(makeEventPairKey(item.sourceContract, evt.eventName));
      }
    }
  }

  const cursor = await blockTrackingService.getCursor();

  logInfo(
    "CirrusService",
    `Loaded activities: ${contractAddresses.size} contracts, ${eventNames.size} event names, cursor: blockNumber=${cursor.blockNumber}, eventIndex=${cursor.eventIndex}, block_timestamp=${cursor.block_timestamp}`
  );
  return {
    contractAddresses: [...contractAddresses],
    eventNames: [...eventNames],
    cursor,
    validPairs,
    positionActivityRoutes,
  };
};

export const getLPTokenTransferEvents = async (
  lpTokenAddresses: string[],
  lpEventNames: string[],
  cursor: EventCursor,
  lastEventId: number
): Promise<ProtocolEvent[]> => {
  if (lpTokenAddresses.length === 0 || lpEventNames.length === 0) {
    return [];
  }

  const params: Record<string, any> = {
    address: buildFilter(lpTokenAddresses),
    or: `(from.eq.${ZERO_ADDRESS},to.eq.${ZERO_ADDRESS})`,
    block_timestamp: `gte.${cursor.block_timestamp}`,
    select: "id,address,block_number,value::text,event_index,transaction_sender,from,to,block_timestamp",
  };

  const data = await getAllRows(
    `/${STRATO_PREFIX}Token-Transfer`,
    params,
    lastEventId
  );

  if (!data.length) {
    return [];
  }

  const wantsMint = lpEventNames.includes("Minted");
  const wantsBurn = lpEventNames.includes("Burned");

  return data
    .filter((item) => {
      const blockNumber = Number(item.block_number);
      const eventIndex = Number(item.event_index || 0);

      if (
        blockNumber < cursor.blockNumber ||
        (blockNumber === cursor.blockNumber && eventIndex <= cursor.eventIndex)
      ) {
        return false;
      }

      const isMint = item.from === ZERO_ADDRESS;
      const isBurn = item.to === ZERO_ADDRESS;
      return (isMint && wantsMint) || (isBurn && wantsBurn);
    })
    .map((item) => {
      const isMint = item.from === ZERO_ADDRESS;
      return {
        address: item.address,
        event_name: isMint ? "Minted" : "Burned",
        block_number: Number(item.block_number),
        block_timestamp: item.block_timestamp,
        event_index: Number(item.event_index || 0),
        transaction_sender:
          item.transaction_sender || (isMint ? item.to : item.from),
        amount: item.value || "0",
      };
    });
};

export const getPositionSourceEvents = async (
  sources: PositionEventSource[],
  cursor: EventCursor,
  activityRoutes: PositionActivityRoutes,
  lastEventId: number
): Promise<ProtocolEvent[]> => {
  if (!sources.length) return [];

  const events: ProtocolEvent[] = [];
  for (const source of sources) {
    const requiredActions = new Set(
      Object.values(source.events).map((event) => event.action)
    );
    const targetActivitySources = [...activityRoutes.entries()]
      .filter(([, routes]) => [...requiredActions].every((action) => routes[action]))
      .map(([sourceContract]) => sourceContract);
    if (!targetActivitySources.length) continue;

    const data = await getAllRows<CirrusEvent>("/event", {
      address: `eq.${source.sourceContract}`,
      event_name: buildFilter(Object.keys(source.events)),
      [`attributes->>${source.targetActivitySourceAttribute}`]: buildFilter(targetActivitySources),
      block_timestamp: `gte.${cursor.block_timestamp}`,
      select:
        "id,address,block_number,event_name,attributes,event_index,transaction_sender,block_timestamp",
    }, lastEventId);

    for (const item of data) {
      const blockNumber = Number(item.block_number);
      const eventIndex = Number(item.event_index || 0);
      if (
        blockNumber < cursor.blockNumber
        || (blockNumber === cursor.blockNumber && eventIndex <= cursor.eventIndex)
      ) {
        continue;
      }

      const event = mapPositionSourceEvent(item, sources, activityRoutes);
      if (event) events.push(event);
    }
  }
  return events;
};

export const getShareTransferEvents = async (
  activityRoutes: PositionActivityRoutes,
  cursor: EventCursor,
  custodyAddresses: Set<string>,
  lastEventId: number
): Promise<ProtocolEvent[]> => {
  const sources = [...activityRoutes.entries()].filter(([, routes]) => routes.Transfer);
  if (!sources.length) return [];

  const data = await getAllRows<CirrusEvent>("/event", {
    address: buildFilter(sources.map(([sourceContract]) => sourceContract)),
    event_name: buildFilter([...new Set(sources.map(([, routes]) => routes.Transfer!))]),
    block_timestamp: `gte.${cursor.block_timestamp}`,
    select:
      "id,address,block_number,event_name,attributes,event_index,transaction_sender,block_timestamp",
  }, lastEventId);

  const events: ProtocolEvent[] = [];
  for (const item of data) {
    const blockNumber = Number(item.block_number);
    const eventIndex = Number(item.event_index || 0);
    if (
      blockNumber < cursor.blockNumber
      || (blockNumber === cursor.blockNumber && eventIndex <= cursor.eventIndex)
    ) {
      continue;
    }

    const event = mapShareTransferEvent(item, activityRoutes, custodyAddresses);
    if (event) events.push(event);
  }
  return events;
};

export const getEventsBatch = async (
  contractAddresses: string[],
  eventNames: string[],
  cursor: EventCursor,
  validPairs: ValidEventPairs,
  positionActivityRoutes: PositionActivityRoutes,
  positionEventSources: PositionEventSource[]
): Promise<ProtocolEvent[]> => {
  if (contractAddresses.length === 0 || eventNames.length === 0) {
    return [];
  }

  const lastEventId = await getLastEventId();
  if (lastEventId === undefined) {
    return [];
  }

  const mapping = loadAttributeMapping();
  const { eventAddresses, lpTokenAddresses, eventEventNames, lpEventNames } =
    splitAddressesAndEvents(contractAddresses, eventNames, mapping);

  const [regularEvents, lpTransferEvents, positionSourceEvents, shareTransferEvents] = await Promise.all([
    queryRegularEvents(
      eventAddresses,
      eventEventNames,
      cursor,
      mapping,
      validPairs,
      lastEventId
    ),
    getLPTokenTransferEvents(lpTokenAddresses, lpEventNames, cursor, lastEventId),
    getPositionSourceEvents(positionEventSources, cursor, positionActivityRoutes, lastEventId),
    getShareTransferEvents(
      positionActivityRoutes,
      cursor,
      new Set(positionEventSources.map((source) => source.sourceContract)),
      lastEventId
    ),
  ]);

  const allEvents = sortEventsByBlock([
    ...regularEvents,
    ...lpTransferEvents,
    ...positionSourceEvents,
    ...shareTransferEvents,
  ]);

  logInfo(
    "CirrusService",
    `Fetched ${allEvents.length} events (${regularEvents.length} regular, ${lpTransferEvents.length} LP transfers, ${positionSourceEvents.length} position source events, ${shareTransferEvents.length} share transfers)`,
    {
      contractAddresses: contractAddresses.length,
      eventNames: eventNames.length,
      cursor: `blockNumber=${cursor.blockNumber}, eventIndex=${cursor.eventIndex}`,
    }
  );

  return allEvents;
};
