# Rate Limiting

`Cloudflare.Workers.RateLimit` (`haskell/cloudflare-workers`) is a binding for
the [Rate Limiting API](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/):
count requests against a key and act on the limit from inside the Worker.

## Configuring a binding

```toml
[[ratelimits]]
name = "MY_RATE_LIMITER"
namespace_id = "1001"

  [ratelimits.simple]
  limit = 100
  period = 60
```

`namespace_id` is any integer unique to the Cloudflare account; `period` is
`10` or `60` seconds. Add more than one `[[ratelimits]]` entry for different
limits (for example free and paid users).

## Usage

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.RateLimit as RateLimit
import           Cloudflare.Workers.Env       (Env)
import           Data.Text                    (Text)

-- One unit per request.
allowed :: Env -> Text -> IO Bool
allowed env user = do
  limiter <- RateLimit.rateLimit env "MY_RATE_LIMITER"
  RateLimit.limit limiter user

-- An expensive operation costs 10 units of the same allowance.
allowedSearch :: Env -> Text -> IO Bool
allowedSearch env user = do
  limiter <- RateLimit.rateLimit env "MY_RATE_LIMITER"
  RateLimit.limitWeighted limiter user 10
```

| Function | Does |
|---|---|
| `rateLimit env name` | The binding with that name. Throws `EnvMissing` if absent and `RateLimitException` if it is not a rate limiter. |
| `limit limiter key` | Counts one unit against `key`; `True` while the key is under its limit. |
| `limitWeighted limiter key delta` | Counts `delta` units against `key`; `True` while the key is under its limit. |

The key is any `Text`: a user id, a path, or a combination. Cloudflare
recommends against keying on an IP address alone, because many users can share
one (mobile networks, privacy proxies) and would be refused together. A call
is allowed while the count is below the limit even if `delta` takes it past
it, so a `limit` of 3 lets two calls of `delta` 2 through and refuses the
third. `delta` must be positive; `0` or less throws `RateLimitException`.

## Guarantees and limits

- **Approximate, and per Cloudflare location.** Counts are eventually
  consistent and separate per location, so requests can exceed the limit while
  counts sync and the same key in two locations has two allowances.
- **Not a strict limit.** Use it to shed load, not to enforce a quota exactly.
- **`delta` (`limitWeighted`) needs Wrangler 4.157.0 or later** in local
  development. `limit` sends only the key, so it works on earlier versions.

## Errors

`RateLimitException` carries the runtime's message when the binding is not a
rate limiter or the call is rejected (a non-positive `delta`). A refused
request is `False`, not an exception.

## Local development and testing

`wrangler dev` simulates the binding (Wrangler 4.36.0 or later), so
`scripts/check-wrangler.mjs` checks the real binding against the `RL` entry in
`test/wrangler.toml`: the limit, weighted calls and a rejected `delta`.
`test/rate-limit.test.mjs` covers the binding lookup and error handling
against a stand-in binding.
