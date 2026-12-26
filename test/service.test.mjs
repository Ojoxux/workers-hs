// The service binding runs against a stand-in Fetcher under Node; the real
// binding to another Worker is checked in check-wrangler.mjs.
import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const worker = await loadWorker("test-worker", { exposeErrors: true });

const calls = [];
const env = {
  GREETING: "hi",
  SERVICE: {
    [Symbol.toStringTag]: "Fetcher",
    fetch: async (...args) => {
      calls.push(args);
      return Response.json({ ok: true });
    },
  },
};

async function call(path) {
  const res = await worker.fetch(new Request(`${BASE}${path}`), env, fakeCtx().ctx);
  return { status: res.status, text: await res.text() };
}

test("fetch sends the request through the binding and reads the response", async () => {
  assert.deepEqual(await call("/service/fetch/SERVICE"), {
    status: 200,
    text: 'status=200 body={"ok":true}',
  });
  const [url, init] = calls.pop();
  assert.equal(url, "https://service.test/echo?x=1");
  assert.equal(init.method, "POST");
  assert.deepEqual(init.headers, [["x-test", "hello"]]);
  assert.equal(await new Response(init.body).text(), "payload");
  assert.equal(init.redirect, "follow");
});

test("a missing binding and one that is not a service are told apart", async () => {
  const saved = env.SERVICE;
  delete env.SERVICE;
  assert.match((await call("/service/fetch/SERVICE")).text, /env: SERVICE is not set/);
  env.SERVICE = { nope: true };
  assert.match((await call("/service/fetch/SERVICE")).text, /service: binding SERVICE is not a service binding/);
  env.SERVICE = saved;
});

test("a binding with fetch but not the Fetcher tag is not a service", async () => {
  const saved = env.SERVICE;
  env.SERVICE = { fetch: async () => new Response("x") };
  try {
    assert.match((await call("/service/fetch/SERVICE")).text, /service: binding SERVICE is not a service binding/);
  } finally {
    env.SERVICE = saved;
  }
});

test("a failed call throws FetchException", async () => {
  const saved = env.SERVICE.fetch;
  env.SERVICE.fetch = async () => {
    throw new TypeError("service worker threw");
  };
  try {
    const res = await call("/service/fetch/SERVICE");
    assert.equal(res.status, 500);
    assert.match(res.text, /fetch https:\/\/service\.test\/echo\?x=1 failed: TypeError: service worker threw/);
  } finally {
    env.SERVICE.fetch = saved;
  }
});
