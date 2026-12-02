import JSONbig from "json-bigint";
import { NonEmptyArray, ProtocolEvent, RewardsAction, EventCursor } from "../../shared/types";

const JSONbigString = JSONbig({ storeAsString: true });

export const ZERO_ADDRESS = "0000000000000000000000000000000000000000";

export const buildFilter = (values: string[]): string => {
  return values.length === 1 ? `eq.${values[0]}` : `in.(${values.join(",")})`;
};

export const parseJson = (input: any): any => {
  if (typeof input === "string") {
    return JSONbigString.parse(input);
  }
  return input;
};

const isEventId = (id: unknown): id is number =>
  Number.isSafeInteger(id) && (id as number) > 0;

// The id in the reply to the newest-event query, or undefined when there is no
// event yet. Any other reply fails the cycle: a skipped cycle would go
// unnoticed, and an id that is not a number would never end a read.
export const parseLastEventId = (data: unknown): number | undefined => {
  if (!Array.isArray(data)) {
    throw new Error("Cirrus did not return a list of rows");
  }
  if (data.length === 0) return undefined;

  const id = data[0]?.id;
  if (!isEventId(id)) {
    throw new Error("Cirrus returned no valid id for the newest event");
  }
  return id;
};

// Every row of a query up to the row with id `lastId`, read in pages ordered by
// id: a page starts after the last id of the one before. `getPage` adds the
// paging parameters it is given to the query, whose `select` must include `id`.
//
// The event reads of a cycle share one cursor, so each has to be complete up to
// the same point. A read that Cirrus cut short at its row limit, or one that
// saw later blocks than the others, would let the cursor pass rows that were
// never processed. A reply that is not a list of rows with ids fails the read.
//
// Stopping at an id is safe only while ids follow block order, since the cursor
// moves by block and event index. They do: slipstream is the only writer and
// inserts each batch's events in block order, in one transaction per batch.
export const readAllPages = async <T>(
  getPage: (paging: Record<string, string | number>) => Promise<unknown>,
  pageSize: number,
  lastId: number
): Promise<T[]> => {
  const rows: T[] = [];
  let after: number | undefined;
  for (;;) {
    const page = await getPage({
      order: "id.asc",
      limit: pageSize,
      ...(after !== undefined && { id: `gt.${after}` }),
    });
    if (!Array.isArray(page)) {
      throw new Error("Cirrus did not return a list of rows");
    }
    for (const row of page) {
      if (!isEventId(row?.id)) {
        throw new Error("Cirrus rows have no valid id to page by");
      }
      if (row.id > lastId) return rows;
      rows.push(row);
    }
    if (page.length < pageSize) return rows;
    after = page[page.length - 1].id;
  }
};

export const sortEventsByBlock = (events: ProtocolEvent[]): ProtocolEvent[] => {
  return events.sort((a, b) => {
    if (a.block_number !== b.block_number) {
      return a.block_number - b.block_number;
    }
    return a.event_index - b.event_index;
  });
};

export const nextCursorAfter = (action: RewardsAction): EventCursor => ({
  blockNumber: action.blockNumber,
  eventIndex: action.eventIndex,
  block_timestamp: action.block_timestamp,
});

// Batches stay contiguous in block order so the cursor can advance after each
// one, and homogeneous because share transfers post through batchHandleTransfer.
export const splitIntoBatches = (
  actions: RewardsAction[],
  maxBatchSize: number
): NonEmptyArray<RewardsAction>[] => {
  const batches: NonEmptyArray<RewardsAction>[] = [];
  for (const action of actions) {
    const current = batches[batches.length - 1];
    if (
      current &&
      current.length < maxBatchSize &&
      Boolean(current[0].recipient) === Boolean(action.recipient)
    ) {
      current.push(action);
    } else {
      batches.push([action]);
    }
  }
  return batches;
};
