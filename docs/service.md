# Service bindings

`Cloudflare.Workers.Service` (`haskell/cloudflare-workers`) calls another
Worker in the same account directly, without a public URL.

## Configuring a binding

```toml
[[services]]
binding = "OTHER"
service = "other-worker"
```

## Usage

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.Fetch   as F
import qualified Cloudflare.Workers.Service as Service
import           Cloudflare.Workers.Env     (Env)

callOther :: Env -> IO F.Response
callOther env = do
  other <- Service.service env "OTHER"
  Service.fetch other
    F.request
      { F.method = "POST"
      , F.url = "https://other/echo?x=1"
      , F.headers = [("x-test", "hello")]
      , F.body = F.bodyText "payload"
      }
```

| Function | Does |
|---|---|
| `service env name` | The service binding with that name. Throws `EnvMissing` if absent and `ServiceException` if it is not a service binding. A service binding is recognised by its `[object Fetcher]` tag (it answers any method name through RPC, so a method check cannot tell it apart from an AI binding or a Durable Object stub). |
| `fetch service req` | Sends `req` to the bound Worker and returns its `F.Response`. A failure to get a response throws `FetchException`, as for `F.fetch`. |

The `[object Fetcher]` tag is only set from compatibility date `2024-09-26`
onwards (the `set_tostring_tag` flag). On an older date every binding reports
`[object Object]` and `service` throws `ServiceException`; raise the date or
add `compatibility_flags = ["set_tostring_tag"]` to `wrangler.toml`.

The request is built like any outgoing `F.Request`: headers, body, method and
redirect mode all apply. The URL's host is not used for routing (service
bindings have no host), but its path and query are.

With the default `Follow`, a redirect from the bound Worker is sent through the
binding again, even to another host, so it reaches the bound Worker rather than
the internet. Use `F.Manual` when passing such responses through, and follow
them yourself.

## Local development and testing

`wrangler dev` resolves service bindings between Workers it runs together.
`scripts/check-wrangler.mjs` starts test-worker with
`-c test/wrangler.toml -c test/service-wrangler.toml`: the second Worker
(`test/service-worker.mjs`) echoes the request as JSON, and the check calls
`/service/fetch/SERVICE` on test-worker and compares the echo.
`test/service.test.mjs` runs the binding against a stand-in Fetcher under
Node.
