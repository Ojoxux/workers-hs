// Client disconnects: the runtime fires request.signal (compatibility date
// 2026-11-17 or later), which Context.onAbort and Context.aborted read.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

async function call(path, signal) {
  const init = signal === undefined ? undefined : { signal };
  const res = await worker.fetch(new Request(`${BASE}${path}`, init), {}, fakeCtx().ctx);
  return res.text();
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitForState(expected, ms = 1000) {
  const deadline = Date.now() + ms;
  let state;
  while (Date.now() < deadline) {
    state = await call("/abort/state");
    if (state === expected) return state;
    await sleep(20);
  }
  return state;
}

test("onAbort runs when the client disconnects", async () => {
  await call("/abort/reset");
  const controller = new AbortController();
  assert.equal(await call("/abort/arm", controller.signal), "armed");
  assert.equal(await call("/abort/state"), "False");
  controller.abort();
  assert.equal(await waitForState("True"), "True");
});

test("onAbort runs at once when the signal is already aborted", async () => {
  await call("/abort/reset");
  assert.equal(await call("/abort/arm", AbortSignal.abort()), "armed");
  assert.equal(await waitForState("True"), "True");
});

test("aborted reports the incoming signal", async () => {
  assert.equal(await call("/abort/aborted"), "False");
  assert.equal(await call("/abort/aborted", AbortSignal.abort()), "True");
});
