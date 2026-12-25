// Workers AI has no local simulation, so these run against a stand-in binding.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

// The worker keeps the env of its first request, so only `run` is swapped.
const env = { GREETING: "hi", AI: { run: undefined } };

async function call(path, run, input = {}) {
  const { ctx } = fakeCtx();
  env.AI.run = run;
  const body = JSON.stringify(["@cf/test/model", input]);
  const req = new Request(`${BASE}${path}`, { method: "POST", body });
  const res = await worker.fetch(req, env, ctx);
  return { status: res.status, text: await res.text() };
}

test("run passes the model and the input, and returns the output", async () => {
  const calls = [];
  const input = { messages: [{ role: "user", content: "こんにちは 🙂 \"q\"\n" }], max_tokens: 16 };
  const output = { choices: [{ message: { content: "やあ 🙂" } }] };
  const res = await call("/ai/run/AI", async (...args) => (calls.push(args), output), input);
  assert.equal(res.status, 200);
  assert.deepEqual(JSON.parse(res.text), output);
  assert.deepEqual(calls, [["@cf/test/model", input, {}]]);
});

test("run decodes the output to the requested type", async () => {
  assert.deepEqual(await call("/ai/typed", async () => ({ words: ["a", "b"] })), { status: 200, text: "a,b" });
});

test("an output that does not decode throws AIException", async () => {
  const { status, text } = await call("/ai/typed", async () => ({ words: 1 }));
  assert.equal(status, 500);
  assert.match(text, /ai: .*words/);
});

test("a rejection throws AIException with the runtime's message", async () => {
  const { status, text } = await call("/ai/run/AI", async () => {
    throw new Error("5007: No such model");
  });
  assert.equal(status, 500);
  assert.match(text, /ai: 5007: No such model/);
});

test("an output that is not JSON is refused, and a stream is cancelled", async () => {
  let cancelled = false;
  const stream = new ReadableStream({ cancel: () => void (cancelled = true) });
  for (const output of [stream, new Uint8Array(1), new Response("x")]) {
    const { status, text } = await call("/ai/run/AI", async () => output);
    assert.equal(status, 500);
    assert.match(text, /ai: the output is not JSON/);
  }
  assert.ok(cancelled);
});

test("a missing binding and one that is not Workers AI are told apart", async () => {
  const run = async () => ({});
  assert.match((await call("/ai/run/NOPE", run)).text, /env: NOPE is not set/);
  assert.match((await call("/ai/run/GREETING", run)).text, /ai: binding GREETING is not Workers AI/);
});

test("runWith passes AI Gateway options and tags as the third argument", async () => {
  const calls = [];
  const run = async (...args) => (calls.push(args), { ok: true });
  const hex = (s) => Buffer.from(s).toString("hex");
  const query = (o) =>
    `gateway=${hex(o.gateway ?? "")}&key=${hex(o.key ?? "")}&ttl=${hex(o.ttl ?? "")}&skip=${hex(o.skip ? "1" : "0")}&tags=${hex(o.tags ?? "")}`;
  const path = `/ai/run-with/AI?${query({ gateway: "my-gw", key: "k1", ttl: "60", skip: true, tags: "a,b" })}`;
  const res = await call(path, run, { prompt: "hi" });
  assert.equal(res.status, 200);
  assert.deepEqual(calls, [
    [
      "@cf/test/model",
      { prompt: "hi" },
      { gateway: { id: "my-gw", cacheKey: "k1", cacheTtl: 60, skipCache: true }, tags: ["a", "b"] },
    ],
  ]);
  await call(`/ai/run-with/AI?${query({})}`, run, {});
  assert.deepEqual(calls.pop()[2], {});
});

test("runStream returns the streamed output and reads it chunk by chunk", async () => {
  const encoder = new TextEncoder();
  const stream = () =>
    new ReadableStream({
      start(c) {
        c.enqueue(encoder.encode('data: {"response":"hi"}\n\n'));
        c.enqueue(encoder.encode("data: [DONE]\n\n"));
        c.close();
      },
    });
  const res = await call("/ai/stream/AI", async () => stream(), { stream: true });
  assert.deepEqual(res, { status: 200, text: 'data: {"response":"hi"}\n\ndata: [DONE]\n\n' });
});

test("runStream refuses an output that is not a stream", async () => {
  const { status, text } = await call("/ai/stream/AI", async () => ({ response: "hi" }), { stream: true });
  assert.equal(status, 500);
  assert.match(text, /ai: the output is not a stream/);
});
