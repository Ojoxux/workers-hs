import { test } from "node:test";
import assert from "node:assert/strict";
import { BASE, fakeCtx, loadWorker } from "./harness.mjs";

const wai = await loadWorker("demo-wai");
const yesod = await loadWorker("demo-yesod");

async function send(worker, path, init) {
  const res = await worker.fetch(new Request(`${BASE}${path}`, init), {}, fakeCtx().ctx);
  return { status: res.status, text: await res.text() };
}

test("demo-wai: root", async () => {
  assert.deepEqual(await send(wai, "/"), { status: 200, text: "Hello from WAI on Cloudflare Workers" });
});

test("demo-wai: path, query and headers", async () => {
  const { status, text } = await send(wai, "/a/b?x=1&y=2", {
    headers: { "X-Demo": "yes", "CF-Connecting-IP": "203.0.113.7" },
  });
  assert.equal(status, 200);
  assert.match(text, /^rawPathInfo: \/a\/b$/m);
  assert.match(text, /^pathInfo: \["a","b"\]$/m);
  assert.match(text, /^rawQueryString: \?x=1&y=2$/m);
  assert.match(text, /^isSecure: False$/m);
  assert.match(text, /^remoteHost: 203\.0\.113\.7:0$/m);
  assert.match(text, /^ {2}x-demo: yes$/m);
});

test("demo-wai: an IPv6 CF-Connecting-IP is the remote host", async () => {
  const { text } = await send(wai, "/echo", { headers: { "CF-Connecting-IP": "2001:db8::1" } });
  assert.match(text, /^remoteHost: \[2001:db8:0:0:0:0:0:1\]:0$/m);
});

test("demo-wai: a Cookie header containing ', ' reaches WAI unchanged", async () => {
  const { text } = await send(wai, "/echo", { headers: { Cookie: "lang=x, _SESSION=ATTACKER" } });
  assert.match(text, /^ {2}cookie: lang=x, _SESSION=ATTACKER$/m);
});

test("demo-wai: a URL fragment is not part of the path or query", async () => {
  const { text } = await send(wai, "/a/b?x=1#frag");
  assert.match(text, /^rawPathInfo: \/a\/b$/m);
  assert.match(text, /^rawQueryString: \?x=1$/m);
});

test("demo-wai: a bare ? is kept in rawQueryString", async () => {
  const { text } = await send(wai, "/echo?");
  assert.match(text, /^rawQueryString: \?$/m);
  assert.match(text, /^queryString: \[\]$/m);
});

test("demo-wai: requestHeaderHost is the Host header", async () => {
  const { text } = await send(wai, "/echo", { headers: { Host: "evil.example" } });
  assert.match(text, /^ {2}host: evil\.example$/m);
  assert.match(text, /^requestHeaderHost: Just "evil\.example"$/m);
});

test("demo-wai: POST body", async () => {
  const { text } = await send(wai, "/echo", {
    method: "POST",
    headers: { "Content-Type": "text/plain" },
    body: "hello body",
  });
  assert.match(text, /^bodyLength: 10$/m);
  assert.match(text, /^body: hello body$/m);
});

test("demo-wai: requestBodyLength from Content-Length", async () => {
  const { text } = await send(wai, "/echo", { method: "POST", headers: { "Content-Length": "10" }, body: "hello body" });
  assert.match(text, /^requestBodyLength: KnownLength 10$/m);
});

test("demo-wai: a Content-Length that is not plain digits is ignored", async () => {
  for (const value of ["-1", "0x10", "18446744073709551616"]) {
    const { text } = await send(wai, "/echo", { method: "POST", headers: { "Content-Length": value }, body: "hello body" });
    assert.match(text, /^requestBodyLength: ChunkedBody$/m, value);
  }
});

test("demo-wai: requestBodyLength is the largest Content-Length", async () => {
  const { text } = await send(wai, "/echo", { method: "POST", headers: { "Content-Length": "18446744073709551615" }, body: "hello body" });
  assert.match(text, /^requestBodyLength: KnownLength 18446744073709551615$/m);
});

test("demo-wai: a streamed upload is chunked", async () => {
  const body = new ReadableStream({
    start(c) {
      c.enqueue(new TextEncoder().encode("hello "));
      c.enqueue(new TextEncoder().encode("body"));
      c.close();
    },
  });
  const { text } = await send(wai, "/echo", { method: "POST", body, duplex: "half" });
  assert.match(text, /^requestBodyLength: ChunkedBody$/m);
  assert.match(text, /^body: hello body$/m);
});

test("demo-wai: no body is KnownLength 0", async () => {
  const { text } = await send(wai, "/echo");
  assert.match(text, /^requestBodyLength: KnownLength 0$/m);
});

test("demo-wai: HEAD", async () => {
  assert.equal((await send(wai, "/", { method: "HEAD" })).status, 200);
});

test("demo-wai: responseStream", async () => {
  assert.deepEqual(await send(wai, "/stream"), { status: 200, text: "chunk one\nchunk two\n" });
});

test("demo-wai: the ExecutionContext is in the vault", async () => {
  assert.deepEqual(await send(wai, "/ctx"), { status: 200, text: "context: yes" });
});

test("demo-wai: a scheduled event is accepted", async () => {
  const controller = { cron: "*/5 * * * *", scheduledTime: 1700000000000, noRetry() {} };
  await wai.scheduled(controller, {}, fakeCtx().ctx);
});

test("a Worker without a scheduled handler fails the event", async () => {
  const controller = { cron: "*/5 * * * *", scheduledTime: 1700000000000, noRetry() {} };
  await assert.rejects(
    () => yesod.scheduled(controller, {}, fakeCtx().ctx),
    /no scheduled handler registered/,
  );
});

test("demo-yesod: routes, templates and 404", async () => {
  const home = await send(yesod, "/");
  assert.equal(home.status, 200);
  assert.match(home.text, /Hello from Yesod on Cloudflare Workers/);

  const hello = await send(yesod, "/hello/world");
  assert.equal(hello.status, 200);
  assert.match(hello.text, /Hello, world!/);

  assert.equal((await send(yesod, "/nope")).status, 404);
});

test("demo-yesod: X-Forwarded-Proto cannot flip the scheme of generated links", async () => {
  // No Host header: guessApproot falls back to relative links.
  const plain = await send(yesod, "/");
  assert.match(plain.text, /href="\/hello\/world"/);

  // A Host header is used as is (workerd builds request.url from it too), but
  // X-Forwarded-Proto does not make the link https.
  const poisoned = await send(yesod, "/", {
    headers: { Host: "evil.example", "X-Forwarded-Proto": "https" },
  });
  assert.match(poisoned.text, /href="http:\/\/evil\.example\/hello\/world"/);
});
