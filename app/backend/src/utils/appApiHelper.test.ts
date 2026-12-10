import assert from "node:assert/strict";
import test from "node:test";
import { AxiosError, InternalAxiosRequestConfig } from "axios";
import { cirrus, cirrusGetAll } from "./appApiHelper";
import { cirrusPageRows } from "../config/config";
import { nodeCallWatch } from "./sharedPromise";

// A per-request adapter that fails the call as the node's answer with `status` (and error
// `code` in its body), or with no answer at all.
const failing = (status?: number, code?: string) => (config: InternalAxiosRequestConfig) =>
  Promise.reject(
    status
      ? new AxiosError(`Request failed with status code ${status}`, AxiosError.ERR_BAD_RESPONSE, config, null, {
          status,
          statusText: "",
          data: { code },
          headers: {},
          config,
        })
      : new AxiosError("socket hang up", "ECONNRESET", config)
  );

// The mark a watch is left with after one failing call made inside it.
const markAfter = async (status?: number, code?: string) => {
  const watch: { failedCall?: string } = {};
  await assert.rejects(nodeCallWatch.run(watch, () => cirrus.get("token", "/BlockApps-Pool", { adapter: failing(status, code) })));
  return watch.failedCall;
};

test("a failed node call marks the watch it runs in; a table, column or embedded table that does not exist yet does not", async () => {
  assert.equal(await markAfter(503), "/BlockApps-Pool 503");
  assert.equal(await markAfter(429), "/BlockApps-Pool 429");
  assert.equal(await markAfter(404), "/BlockApps-Pool 404");
  assert.equal(await markAfter(), "/BlockApps-Pool ECONNRESET");
  assert.equal(await markAfter(404, "42P01"), undefined);
  assert.equal(await markAfter(400, "42703"), undefined);
  assert.equal(await markAfter(400, "PGRST200"), undefined);
});

test("a failed node call outside any watch rejects with its own error", async () => {
  await assert.rejects(cirrus.get("token", "/BlockApps-Pool", { adapter: failing(503) }), {
    message: "Request failed with status code 503",
  });
});

test("cirrusGetAll reads a page at a time, in the given order, until a short page", async (t) => {
  const rows = Array.from({ length: 2 * cirrusPageRows + 3 }, (_, id) => ({ id }));
  const asked: Record<string, any>[] = [];
  t.mock.method(cirrus, "get", (async (_token: string, _url: string, config: { params: Record<string, any> }) => {
    asked.push(config.params);
    return { data: rows.slice(config.params.offset, config.params.offset + config.params.limit) };
  }) as any);
  assert.deepEqual(await cirrusGetAll("token", "/event", { address: "eq.1", order: "id.asc" }), rows);
  assert.deepEqual(
    asked.map(({ offset, limit, order }) => [offset, limit, order]),
    [0, 1, 2].map((page) => [page * cirrusPageRows, cirrusPageRows, "id.asc"])
  );
});
