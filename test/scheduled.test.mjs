// Cron triggers: the scheduled handler registered with Entry.runWorkerWith.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

async function state() {
  const res = await worker.fetch(new Request(`${BASE}/scheduled/state`), {}, fakeCtx().ctx);
  return res.text();
}

test("scheduled receives the cron expression and time, and can call noRetry", async () => {
  const controller = {
    cron: "*/5 * * * *",
    scheduledTime: 1700000000000,
    retried: false,
    noRetry() {
      this.retried = true;
    },
  };
  const { ctx, pending } = fakeCtx();
  await worker.scheduled(controller, {}, ctx);
  assert.equal(controller.retried, true);
  assert.equal(await state(), "*/5 * * * * 2023-11-14 22:13:20 UTC");
  assert.equal(pending.length, 1);
  await Promise.all(pending);
});

test("a failing scheduled handler rejects and is logged", async () => {
  const logged = [];
  const original = console.error;
  console.error = (...args) => logged.push(args.join(" "));
  try {
    const controller = { cron: "fail", scheduledTime: 0, noRetry() {} };
    await assert.rejects(() => worker.scheduled(controller, {}, fakeCtx().ctx), /scheduled boom/);
  } finally {
    console.error = original;
  }
  assert.ok(logged.some((line) => line.includes("unhandled exception in scheduled event")), logged.join("\n"));
});
