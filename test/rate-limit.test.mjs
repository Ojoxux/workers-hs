// The binding lookup and error handling run against a stand-in binding; the
// real binding is simulated by wrangler dev and checked in check-wrangler.mjs.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

// The worker keeps the env of its first request, so only `RL.limit` is swapped.
const env = { GREETING: "hi", RL: { limit: undefined } };

async function call(path, limit) {
  env.RL.limit = limit;
  const res = await worker.fetch(new Request(`${BASE}${path}`), env, fakeCtx().ctx);
  return { status: res.status, text: await res.text() };
}

test("limit passes the key and a delta of 1, and maps success to allowed", async () => {
  const calls = [];
  const limit = async (...args) => (calls.push(args), { success: true });
  assert.deepEqual(await call("/rate/limit/RL/user-1", limit), { status: 200, text: "allowed" });
  assert.deepEqual(await call("/rate/limit/RL/user-2", async (...args) => (calls.push(args), { success: false })), {
    status: 200,
    text: "limited",
  });
  assert.deepEqual(calls, [
    [{ key: "user-1", delta: 1 }],
    [{ key: "user-2", delta: 1 }],
  ]);
});

test("limitWeighted passes the delta", async () => {
  const calls = [];
  const res = await call("/rate/weighted/RL/search/10", async (...args) => (calls.push(args), { success: true }));
  assert.deepEqual(res, { status: 200, text: "allowed" });
  assert.deepEqual(calls, [[{ key: "search", delta: 10 }]]);
});

test("a rejected call throws RateLimitException with the runtime's message", async () => {
  const { status, text } = await call("/rate/weighted/RL/k/0", async () => {
    throw new RangeError("delta must be non-zero");
  });
  assert.equal(status, 500);
  assert.match(text, /rate-limit: delta must be non-zero/);
});

test("a missing binding and one that is not a rate limiter are told apart", async () => {
  const limit = async () => ({ success: true });
  assert.match((await call("/rate/limit/NOPE/k", limit)).text, /env: NOPE is not set/);
  assert.match((await call("/rate/limit/GREETING/k", limit)).text, /rate-limit: binding GREETING is not a rate limit/);
});
