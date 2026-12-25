import { after, before, test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker, startUpstream } from "./harness.mjs";

let upstream;
let worker;

before(async () => {
  upstream = await startUpstream();
  // exposeErrors: several tests assert on the exception text in 500 bodies.
  worker = await loadWorker("test-worker", { exposeErrors: true });
});
after(() => upstream.close());

async function send(path, init) {
  const { ctx } = fakeCtx();
  return worker.fetch(new Request(`${BASE}${path}`, init), { UPSTREAM: upstream.url }, ctx);
}

test("method, headers and body reach the upstream", async () => {
  const res = await send("/fetch/roundtrip");
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { method: "PUT", xtest: "hello", body: "payload" });
});

test("4xx and 5xx are responses, not exceptions", async () => {
  assert.equal(await (await send("/fetch/status/404")).text(), "status=404");
  assert.equal(await (await send("/fetch/status/503")).text(), "status=503");
});

test("a proxied request streams its body and returns the upstream response", async () => {
  const res = await send("/fetch/proxy", { method: "POST", body: "streamed" });
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("x-upstream"), "yes");
  assert.deepEqual(await res.json(), { method: "POST", xtest: null, body: "streamed" });
});

test("a network failure throws FetchException", async () => {
  const res = await send("/fetch/unreachable");
  assert.equal(res.status, 500);
  assert.match(await res.text(), /fetch http:\/\/127\.0\.0\.1:1\/ failed: TypeError/);
});

test("a JS exception keeps its name", async () => {
  const res = await send("/fetch/badurl");
  assert.equal(res.status, 500);
  assert.match(await res.text(), /fetch not a url failed: TypeError: /);
});

test("redirect: error rejects a redirect without following it", async () => {
  const before = upstream.hits.length;
  const res = await send("/fetch/redirect-error");
  assert.equal(res.status, 200);
  assert.match(await res.text(), /^rejected: fetch .* failed: TypeError/);
  assert.deepEqual(upstream.hits.slice(before).map((h) => h.url), ["/redirect"]);
});

test("redirect: manual returns the redirect response", async () => {
  const res = await send("/fetch/redirect-manual");
  assert.equal(await res.text(), "status=302");
});

test("a replaced body does not keep the inbound content-length", async () => {
  const res = await send("/fetch/rewrite", {
    method: "POST",
    headers: { "content-length": "13" },
    body: "original body",
  });
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { method: "POST", xtest: null, body: "rewritten" });
});
