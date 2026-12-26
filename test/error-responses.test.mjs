// What a client sees when a request fails: by default only a generic 500 and
// a ray id, with the details in console.error under the same id; with
// exposeErrors the details are in the body too.

import { test } from "node:test";
import assert from "node:assert/strict";
import { makeWorker } from "../runtime/runtime.mjs";
import { BASE, fakeCtx, loadWasm, loadWorker } from "./harness.mjs";

/** Run `fn` with console.error captured; returns [result, logged lines]. */
async function capturingErrors(fn) {
  const logged = [];
  const original = console.error;
  console.error = (...args) => logged.push(args.join(" "));
  try {
    return [await fn(), logged.join("\n")];
  } finally {
    console.error = original;
  }
}

async function get(worker, path, headers = {}) {
  const res = await worker.fetch(new Request(`${BASE}${path}`, { headers }), {}, fakeCtx().ctx);
  return { status: res.status, type: res.headers.get("content-type"), text: await res.text() };
}

const worker = await loadWorker("test-worker");

test("an exception becomes a generic 500 carrying the cf-ray id", async () => {
  const [res, logged] = await capturingErrors(() =>
    get(worker, "/env/var/NOPE", { "cf-ray": "test-ray-1" }),
  );
  assert.equal(res.status, 500);
  assert.equal(res.type, "text/plain; charset=utf-8");
  assert.equal(res.text, "Internal Server Error\nray: test-ray-1\n");
  assert.ok(!res.text.includes("NOPE"));
  assert.match(logged, /env: NOPE is not set/);
  assert.match(logged, /test-ray-1/);
});

test("without cf-ray a generated id links the body to the log", async () => {
  const [res, logged] = await capturingErrors(() => get(worker, "/env/var/NOPE"));
  assert.equal(res.status, 500);
  const m = res.text.match(/^Internal Server Error\nray: (\S+)\n$/);
  assert.ok(m, JSON.stringify(res.text));
  assert.ok(logged.includes(m[1]), logged);
  assert.match(logged, /env: NOPE is not set/);
});

test("exposeErrors: true puts the details in the body", async () => {
  const exposing = await loadWorker("test-worker", { exposeErrors: true });
  const [res] = await capturingErrors(() =>
    get(exposing, "/env/var/NOPE", { "cf-ray": "test-ray-1" }),
  );
  assert.equal(res.status, 500);
  assert.match(res.text, /env: NOPE is not set/);
  assert.match(res.text, /ray: test-ray-1/);
});

function flakyJsffi(jsffi) {
  let calls = 0;
  return (exports) => {
    calls += 1;
    if (calls === 1) throw new Error("injected boot failure");
    return jsffi(exports);
  };
}

test("a failed boot becomes a generic 500 and is still retried", async () => {
  const { wasmModule, jsffi } = await loadWasm("test-worker");
  const booting = makeWorker(wasmModule, flakyJsffi(jsffi));

  const [first, logged] = await capturingErrors(() =>
    get(booting, "/hello", { "cf-ray": "test-ray-2" }),
  );
  assert.equal(first.status, 500);
  assert.equal(first.text, "Internal Server Error\nray: test-ray-2\n");
  assert.ok(!first.text.includes("injected boot failure"));
  assert.match(logged, /injected boot failure/);
  assert.match(logged, /test-ray-2/);

  const second = await get(booting, "/hello");
  assert.equal(second.status, 200);
  assert.equal(second.text, "hello");
});

// A tiny wasm module whose handleRequest export throws: the shape of an
// exception escaping the Haskell handler (an unsafe import that threw).
function throwingHandleRequestModule() {
  const u32 = (n) => {
    const a = [];
    do {
      let b = n & 0x7f;
      n >>>= 7;
      if (n) b |= 0x80;
      a.push(b);
    } while (n);
    return a;
  };
  const sec = (id, body) => [id, ...u32(body.length), ...body];
  const typeSec = sec(1, [2, 0x60, 0x02, 0x7f, 0x7f, 0x00, 0x60, 0x00, 0x00]);
  const modName = [...Buffer.from("ghc_wasm_jsffi")];
  const importSec = sec(2, [1, modName.length, ...modName, 4, 0x62, 0x6f, 0x6f, 0x6d, 0x00, 1]);
  const funcSec = sec(3, [1, 0]);
  const exportSec = sec(7, [2, 13, ...Buffer.from("handleRequest"), 0x00, 1, 11, ...Buffer.from("_initialize"), 0x00, 1]);
  const codeSec = sec(10, [1, 4, 0x00, 0x10, 0x00, 0x0b]);
  return WebAssembly.compile(
    new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...typeSec, ...importSec, ...funcSec, ...exportSec, ...codeSec]),
  );
}

test("a rejection from handleRequest becomes a generic 500, not a crash", async () => {
  const wasmModule = await throwingHandleRequestModule();
  let boots = 0;
  const jsffi = (exports) => {
    boots += 1;
    exports.setEnv = async () => {};
    exports.workerMain = async () => {};
    return { boom: () => { throw new Error("injected handleRequest rejection"); } };
  };
  const worker = makeWorker(wasmModule, jsffi);
  const [res, logged] = await capturingErrors(() =>
    get(worker, "/hello", { "cf-ray": "test-ray-4" }),
  );
  assert.equal(res.status, 500);
  assert.equal(res.text, "Internal Server Error\nray: test-ray-4\n");
  assert.match(logged, /injected handleRequest rejection/);
  assert.match(logged, /test-ray-4/);
  assert.equal(boots, 1);

  // The instance that threw is dropped, so the next request boots a fresh one.
  const [second] = await capturingErrors(() => get(worker, "/hello", { "cf-ray": "test-ray-5" }));
  assert.equal(second.status, 500);
  assert.equal(boots, 2);
});

test("exposeErrors: true keeps the boot stack in the body", async () => {
  const { wasmModule, jsffi } = await loadWasm("test-worker");
  const booting = makeWorker(wasmModule, flakyJsffi(jsffi), { exposeErrors: true });

  const [first] = await capturingErrors(() => get(booting, "/hello", { "cf-ray": "test-ray-3" }));
  assert.equal(first.status, 500);
  assert.match(first.text, /wasm boot failed: .*injected boot failure/);
  assert.match(first.text, /ray: test-ray-3\n$/);
});
