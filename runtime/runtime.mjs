// The JavaScript half of cloudflare-workers.
//
//   import { makeWorker } from "workers-hs";
//   export default makeWorker(wasmModule, jsffi);
//
// Boots the Haskell wasm reactor module once per isolate and forwards every
// fetch event to the `handleRequest` export, every scheduled (cron) event to
// `handleScheduled` and every queue batch to `handleQueue`, all defined by
// Cloudflare.Workers.Entry.
//
// Boot order, on the first event:
//   1. string-valued env entries become the WASI environ (unless envAsEnviron
//      is false), so System.Environment.lookupEnv sees Secrets and vars
//   2. instantiate, tying the JSFFI knot
//   3. _initialize: wasm constructors and the Haskell RTS
//   4. setEnv(env, exposeErrors): hands the env object to Haskell
//   5. workerMain(): the application's main, which calls runWorker
//
// A failure, in the boot or in a request, is answered with a bare 500 and a
// ray id (the cf-ray header, or a generated UUID); the details go to
// console.error under the same id. exposeErrors: true, for development, puts
// the details in the response body as well. A scheduled event that fails is
// logged and rethrown, so Cloudflare sees the invocation as failed; a queue
// batch that fails is logged and rethrown, so Cloudflare retries the batch.
//
// Instantiation happens on the first event rather than at module scope, so
// it is billed as request time instead of against the startup CPU limit.

import { createWasi } from "./wasi.mjs";

// The request's cf-ray header, or a fresh UUID when it has none: ties a 500
// body to its console.error line. Cloudflare.Workers.Entry does the same.
function rayId(request) {
  try {
    const ray = request.headers.get("cf-ray");
    if (ray) return ray;
  } catch {}
  return crypto.randomUUID();
}

export function makeWorker(wasmModule, jsffi, { envAsEnviron = true, exposeErrors = false } = {}) {
  exposeErrors = exposeErrors === true;
  let booted = null;

  async function boot(env) {
    const environ = envAsEnviron
      ? Object.fromEntries(
          Object.entries(env).filter(([, value]) => typeof value === "string"),
        )
      : {};
    const wasi = createWasi({ env: environ });

    // The JSFFI imports need the instance's exports, which do not exist until
    // instantiation finishes: pass a table that is filled in afterwards.
    const exports = {};
    const instance = await WebAssembly.instantiate(wasmModule, {
      wasi_snapshot_preview1: wasi.imports,
      ghc_wasm_jsffi: jsffi(exports),
    });
    Object.assign(exports, instance.exports);
    wasi.initialize(instance);

    await instance.exports.setEnv(env, exposeErrors);
    await instance.exports.workerMain();
    return instance;
  }

  async function ensureBoot(env) {
    if (booted === null) booted = boot(env);
    const pending = booted;
    try {
      return await pending;
    } catch (err) {
      // Let the next event retry rather than wedging the isolate, unless a
      // later event has already started a new boot.
      if (booted === pending) booted = null;
      throw err;
    }
  }

  // A JS exception that unwound through the RTS leaves the instance unusable,
  // so drop it and let the next event boot a fresh one. Only clear `booted` if
  // it still holds the instance that failed, so a newer boot is not dropped.
  async function dropBoot(instance) {
    if (booted === null) return;
    let current = null;
    try {
      current = await booted;
    } catch {}
    if (current === instance) booted = null;
  }

  return {
    async fetch(request, env = {}, ctx) {
      let instance;
      try {
        instance = await ensureBoot(env);
      } catch (err) {
        const detail = `wasm boot failed: ${err?.stack ?? err}\n`;
        const rayLine = `ray: ${rayId(request)}\n`;
        console.error(detail + rayLine);
        return new Response(exposeErrors ? detail + rayLine : `Internal Server Error\n${rayLine}`, {
          status: 500,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }

      // A rejection here is a JS exception that escaped the Haskell handler
      // before its first await (an unsafe import that threw, or a bug in the
      // bridge). Answer with the same generic 500 rather than letting the
      // Worker fail with 1101, and drop the broken instance.
      try {
        return await instance.exports.handleRequest(request, ctx);
      } catch (err) {
        await dropBoot(instance);
        const detail = `handleRequest failed: ${err?.stack ?? err}\n`;
        const rayLine = `ray: ${rayId(request)}\n`;
        console.error(detail + rayLine);
        return new Response(exposeErrors ? detail + rayLine : `Internal Server Error\n${rayLine}`, {
          status: 500,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
    },

    async scheduled(controller, env = {}, ctx) {
      let instance;
      try {
        instance = await ensureBoot(env);
      } catch (err) {
        console.error(`wasm boot failed in scheduled event: ${err?.stack ?? err}\n`);
        throw err;
      }

      return instance.exports.handleScheduled(controller, ctx);
    },

    async queue(batch, env = {}, ctx) {
      let instance;
      try {
        instance = await ensureBoot(env);
      } catch (err) {
        console.error(`wasm boot failed in queue event: ${err?.stack ?? err}\n`);
        throw err;
      }

      return instance.exports.handleQueue(batch, ctx);
    },
  };
}
