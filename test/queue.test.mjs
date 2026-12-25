// The producer runs against a stand-in binding and the consumer against a
// stand-in batch; the real producer and consumer are simulated by wrangler dev
// and checked in check-wrangler.mjs.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

const calls = [];
const env = {
  GREETING: "hi",
  QUEUE: {
    send: async (...args) => (calls.push(["send", ...args]), { metadata: { metrics: {} } }),
    sendBatch: async (...args) => (calls.push(["sendBatch", ...args]), { metadata: { metrics: {} } }),
    metrics: async () => ({
      backlogCount: 2,
      backlogBytes: 20,
      oldestMessageTimestamp: new Date(1700000000000),
    }),
  },
};

async function call(path) {
  const res = await worker.fetch(new Request(`${BASE}${path}`), env, fakeCtx().ctx);
  return { status: res.status, text: await res.text() };
}

test("send encodes the body as JSON and sends no options by default", async () => {
  assert.deepEqual(await call("/queue/send/hello"), { status: 200, text: "sent" });
  assert.deepEqual(calls.pop(), ["send", { kind: "hello" }, {}]);
});

test("sendWith passes delaySeconds", async () => {
  await call("/queue/send-delay/5");
  assert.deepEqual(calls.pop(), ["send", { kind: "delayed" }, { delaySeconds: 5 }]);
});

test("sendBatch passes messages and per-message delays", async () => {
  await call("/queue/batch");
  assert.deepEqual(calls.pop(), [
    "sendBatch",
    [{ body: { kind: "b1" } }, { body: { kind: "b2" }, delaySeconds: 0 }],
    undefined,
  ]);
});

test("metrics decodes the counts and timestamp", async () => {
  assert.deepEqual(await call("/queue/metrics"), {
    status: 200,
    text: "(2,20,Just 2023-11-14 22:13:20 UTC)",
  });
});

test("a missing binding and one that is not a queue are told apart", async () => {
  const saved = env.QUEUE;
  delete env.QUEUE;
  assert.match((await call("/queue/send/x")).text, /env: QUEUE is not set/);
  env.QUEUE = { nope: true };
  assert.match((await call("/queue/send/x")).text, /queue: binding QUEUE is not a queue/);
  env.QUEUE = saved;
});

test("a rejected send throws QueueException with the runtime's message", async () => {
  const saved = env.QUEUE.send;
  env.QUEUE.send = async () => {
    throw new Error("message too large");
  };
  try {
    const res = await call("/queue/send/x");
    assert.equal(res.status, 500);
    assert.match(res.text, /queue: message too large/);
  } finally {
    env.QUEUE.send = saved;
  }
});

// --- consumer, against a stand-in MessageBatch -----------------------------

function standInBatch(bodies, queue = "workers-hs-test") {
  const actions = [];
  const messages = bodies.map((body, i) => ({
    id: `m${i + 1}`,
    timestamp: new Date(1700000000000),
    body,
    attempts: i + 1,
    ack: () => actions.push(`ack m${i + 1}`),
    retry: (opts) => actions.push(opts ? `retry m${i + 1} ${opts.delaySeconds}` : `retry m${i + 1}`),
  }));
  const batch = {
    queue,
    messages,
    ackAll: () => actions.push("ackAll"),
    retryAll: (opts) => actions.push(opts ? `retryAll ${opts.delaySeconds}` : "retryAll"),
  };
  return { batch, actions };
}

test("the queue handler reads the batch and acks each message", async () => {
  await call("/queue/reset");
  const { batch, actions } = standInBatch([{ hello: "world" }]);
  const { ctx, pending } = fakeCtx();
  await worker.queue(batch, {}, ctx);
  assert.deepEqual(actions, ["ack m1"]);
  assert.equal(pending.length, 1);
  await Promise.all(pending);
  assert.deepEqual(await call("/queue/received"), {
    status: 200,
    text: "workers-hs-test m1 attempts=1 ts=2023-11-14 22:13:20 UTC body={\"hello\":\"world\"}\n",
  });
});

test("the queue handler can retry a message, ack or retry the whole batch", async () => {
  const { batch, actions } = standInBatch([
    { action: "retry" },
    { action: "ack-all" },
    { action: "retry-all" },
  ]);
  await worker.queue(batch, {}, fakeCtx().ctx);
  assert.deepEqual(actions, ["retry m1 5", "ackAll", "retryAll 5"]);
});

test("a failing queue handler rejects and is logged", async () => {
  const logged = [];
  const original = console.error;
  console.error = (...args) => logged.push(args.join(" "));
  try {
    const { batch } = standInBatch([{ action: "fail" }]);
    await assert.rejects(() => worker.queue(batch, {}, fakeCtx().ctx), /queue boom/);
  } finally {
    console.error = original;
  }
  assert.ok(logged.some((line) => line.includes("unhandled exception in queue event")), logged.join("\n"));
});
