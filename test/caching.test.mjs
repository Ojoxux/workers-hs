// Workers Caching has no local simulation (ctx.cache is missing under wrangler
// dev), so these run against a stand-in ctx.cache.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

function query({ tags = "", prefixes = "", all = false }) {
  const hex = (s) => Buffer.from(s).toString("hex");
  return `tags=${hex(tags)}&prefixes=${hex(prefixes)}&all=${hex(all ? "1" : "0")}`;
}

async function call(action, options, cache) {
  const ctx = { waitUntil: () => {}, cache };
  const res = await worker.fetch(new Request(`${BASE}/caching/${action}?${query(options)}`), {}, ctx);
  return { status: res.status, text: await res.text() };
}

test("purge passes tags and path prefixes, and decodes the result", async () => {
  const calls = [];
  const cache = {
    purge: async (options) => (calls.push(options), { success: true, errors: [] }),
  };
  const res = await call("purge", { tags: "post-1,list", prefixes: "/blog/,/news/" }, cache);
  assert.deepEqual(res, { status: 200, text: "True" });
  assert.deepEqual(calls, [{ tags: ["post-1", "list"], pathPrefixes: ["/blog/", "/news/"] }]);
});

test("invalidate passes purgeEverything alone", async () => {
  const calls = [];
  const cache = {
    invalidate: async (options) => (calls.push(options), { success: true, errors: [] }),
  };
  const res = await call("invalidate", { all: true }, cache);
  assert.deepEqual(res, { status: 200, text: "True" });
  assert.deepEqual(calls, [{ purgeEverything: true }]);
});

test("empty options are sent as an empty object", async () => {
  const calls = [];
  const cache = { purge: async (options) => (calls.push(options), { success: false, errors: [{ code: 1000, message: "nothing selected" }] }) };
  const res = await call("purge", {}, cache);
  assert.deepEqual(calls, [{}]);
  assert.deepEqual(res, { status: 200, text: "False 1000=nothing selected" });
});

test("a missing ctx.cache throws CachingException", async () => {
  const { status, text } = await call("purge", { all: true }, undefined);
  assert.equal(status, 500);
  assert.match(text, /caching: this Worker has no ctx\.cache/);
});

test("a rejected call throws CachingException with the runtime's message", async () => {
  const cache = {
    purge: async () => {
      throw new TypeError("purgeEverything cannot be combined with tags");
    },
  };
  const { status, text } = await call("purge", { all: true }, cache);
  assert.equal(status, 500);
  assert.match(text, /caching: purgeEverything cannot be combined with tags/);
});
