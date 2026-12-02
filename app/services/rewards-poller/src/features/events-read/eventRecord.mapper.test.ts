import assert from "node:assert/strict";
import test from "node:test";
import { RewardsAction } from "../../shared/types";
import { parseLastEventId, readAllPages, splitIntoBatches } from "./eventRecord.mapper";

const action = (eventIndex: number, recipient?: string): RewardsAction => ({
  sourceContract: "1111111111111111111111111111111111111111",
  eventName: recipient ? "Transfer" : "Deposit",
  user: "2222222222222222222222222222222222222222",
  recipient,
  amount: "1",
  blockNumber: 100,
  block_timestamp: "2026-09-03 12:00:00 UTC",
  eventIndex,
});

test("keeps batches contiguous, homogeneous and within the size limit", () => {
  const recipient = "3333333333333333333333333333333333333333";
  const batches = splitIntoBatches(
    [action(1), action(2), action(3), action(4, recipient), action(5, recipient), action(6), action(7)],
    2
  );

  assert.deepEqual(
    batches.map((batch) => batch.map((item) => item.eventIndex)),
    [[1, 2], [3], [4, 5], [6, 7]]
  );
});

test("returns no batches for no actions", () => {
  assert.deepEqual(splitIntoBatches([], 50), []);
});

// A Cirrus table of rows with ids 1..count, answering a page request the way
// PostgREST does: filter by `id=gt.N`, order by id, cut at `limit`.
const cirrusTable = (count: number) => {
  const rows = Array.from({ length: count }, (_, i) => ({ id: i + 1 }));
  const requests: Record<string, string | number>[] = [];
  const getPage = async (paging: Record<string, string | number>) => {
    requests.push(paging);
    const after = paging.id ? Number(String(paging.id).replace("gt.", "")) : 0;
    return rows.filter((row) => row.id > after).slice(0, Number(paging.limit));
  };
  return { rows, requests, getPage };
};

test("reads every page, each starting after the last id of the one before", async () => {
  const table = cirrusTable(2500);
  const rows = await readAllPages<{ id: number }>(table.getPage, 1000, 2500);

  assert.deepEqual(rows.map((row) => row.id), table.rows.map((row) => row.id));
  assert.deepEqual(table.requests, [
    { order: "id.asc", limit: 1000 },
    { order: "id.asc", limit: 1000, id: "gt.1000" },
    { order: "id.asc", limit: 1000, id: "gt.2000" },
  ]);
});

test("asks once more after a full page, in case it was cut", async () => {
  const table = cirrusTable(2000);
  const rows = await readAllPages(table.getPage, 1000, 2000);

  assert.equal(rows.length, 2000);
  assert.equal(table.requests.length, 3);
});

test("stops at the last id of the cycle, also for rows that arrive while it reads", async () => {
  const table = cirrusTable(1500);
  const getPage = async (paging: Record<string, string | number>) => {
    const page = await table.getPage(paging);
    table.rows.push({ id: table.rows.length + 1 });
    return page;
  };
  const rows = await readAllPages<{ id: number }>(getPage, 1000, 1200);

  assert.equal(rows.length, 1200);
  assert.equal(rows[rows.length - 1].id, 1200);
});

test("fails rather than return part of a read", async () => {
  await assert.rejects(readAllPages(async () => ({ message: "error" }), 1000, 10));
  await assert.rejects(readAllPages(async () => [{ address: "no id selected" }], 1000, 10));
  await assert.rejects(readAllPages(async () => [{ id: "7" }], 1000, 10));
});

test("takes the newest event id, and none from a table without events", () => {
  assert.equal(parseLastEventId([{ id: 5807311 }]), 5807311);
  assert.equal(parseLastEventId([]), undefined);
});

test("fails on a reply without a valid newest event id", () => {
  const replies = [{ message: "error" }, null, [{}], [null], [{ id: "invalid" }], [{ id: "7" }], [{ id: 0 }], [{ id: -1 }], [{ id: 1.5 }]];
  for (const reply of replies) {
    assert.throws(() => parseLastEventId(reply), JSON.stringify(reply));
  }
});
