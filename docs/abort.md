# Client disconnects

A client can go away before the response is finished. Since compatibility date
`2026-11-17` the incoming `Request` carries an `AbortSignal` that fires when
that happens, and `Cloudflare.Workers.Context` exposes it:

| Function | Does |
|---|---|
| `onAbort ctx action` | Runs `action` on its own Haskell thread when the client disconnects. If it has already disconnected, `action` runs at once. An exception in it is written to `console.error` and otherwise ignored. |
| `aborted ctx` | `True` if the client has disconnected. |

## Usage

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.Context as Context

-- Stop an expensive job when the client leaves.
work :: Context.Context -> IO () -> IO () -> IO ()
work ctx cancel job = do
  Context.onAbort ctx cancel
  job
```

With WAI or Yesod the per-request `Context` is in the request's vault, so the
application does not need to thread it:

```haskell
{-# LANGUAGE OverloadedStrings #-}

import           Network.Wai
import           Network.Wai.Handler.Cloudflare (requestContext)
import qualified Cloudflare.Workers.Context     as Context

app :: Application
app req respond = do
  let ctx = requestContext req
  case ctx of
    Just c  -> Context.onAbort c (logLeft)
    Nothing -> pure ()
  respond (responseLBS status200 [] "ok")
```

## Compatibility

The signal fires on client disconnect from `2026-11-17`. On an earlier
compatibility date, add `enable_request_signal` to `compatibility_flags`;
without the flag or the date, `request.signal` exists but never aborts, so
`onAbort` never runs and `aborted` is always `False`.

`onAbort` registers the action with `ctx.waitUntil`, so it can still do
asynchronous work (a `fetch`, a KV or D1 write) after the client has gone.

## Local development and testing

`wrangler dev` does not deliver client disconnects while the handler is still
running to return a response: aborting such a request never fires
`request.signal`. It does deliver one when the client aborts partway through a
streamed response body, so `scripts/check-wrangler.mjs` aborts
`/abort/stream` and checks that the `onAbort` action ran. `test/abort.test.mjs`
drives the signal directly with Node's `AbortController` (a `Request` built
with `signal`) for the rest: an abort after registration, an already-aborted
signal, and `aborted`.
