# Workers Cache

`Cloudflare.Workers.Caching` (`haskell/cloudflare-workers`) binds the purge
and invalidate calls of
[Workers Cache](https://developers.cloudflare.com/workers/cache/): the edge
cache that stores a Worker's own responses and serves them without running the
Worker.

Do not confuse it with [the Cache API](cache.md) (`caches.default`), which is
a separate store a Worker reads and writes itself. Operations on one do not
affect the other; `ctx.cache.purge()` and `ctx.cache.invalidate()` act on
Workers Cache only.

## Enabling Workers Cache

Workers Cache needs no Haskell binding; it sits in front of the Worker and
caches responses according to their `Cache-Control` headers. Turn it on in
`wrangler.toml`:

```toml
[cache]
enabled = true
```

A response with `Cache-Control: public, max-age=3600` is then stored on a
miss and served from the cache (with `Cf-Cache-Status: HIT`) without calling
the Worker. Responses with `Set-Cookie`, or requests with `Authorization`,
bypass the cache automatically.

## Purging and invalidating

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.Caching as Caching
import           Cloudflare.Workers.Context (Context)

-- After a write, delete the responses tagged with this post's id.
afterEdit :: Context -> IO Caching.PurgeResult
afterEdit ctx =
  Caching.purge ctx
    Caching.defaultPurgeOptions
      { Caching.purgeTags = ["post-42", "post-list"] }

-- Or mark everything under /blog/ stale, to be revalidated on the next request.
afterDeploy :: Context -> IO Caching.PurgeResult
afterDeploy ctx =
  Caching.invalidate ctx
    Caching.defaultPurgeOptions { Caching.purgePathPrefixes = ["/blog/"] }
```

| Function | Does |
|---|---|
| `purge ctx opts` | Deletes the matching cached responses, so the next request is a miss. |
| `invalidate ctx opts` | Keeps them but marks them stale, so the next request revalidates with the Worker: the cache sends a conditional request from the stored `ETag` or `Last-Modified`, and a `304` keeps the stored body while a `200` replaces it. |

`PurgeOptions` selects responses by `purgeTags` (the response's `Cache-Tag`
header), by `purgePathPrefixes`, or with `purgeEverything`. Fields are
unioned, not intersected; `purgeEverything` must be used on its own. Start
from `defaultPurgeOptions`, which selects nothing, and set at least one field.

Both calls are scoped to the Worker's entrypoint that called them and resolve
to a `PurgeResult`:

```haskell
data PurgeResult = PurgeResult
  { purgeSuccess :: Bool
  , purgeErrors  :: [PurgeError]  -- code and message
  }
```

`purgeSuccess` is `False` when the request was refused, for example because it
was rate-limited (Workers Cache always uses the free-tier purge limits).

## Errors

`CachingException` is thrown when the call cannot be made at all: `ctx.cache`
is missing (under `wrangler dev`, or when the Worker does not have Workers
Cache), or the runtime rejects the options. A purge that runs but fails is a
`PurgeResult` with `purgeSuccess = False`, not an exception.

## Local development and testing

`wrangler dev` does not simulate Workers Cache: `ctx.cache` is `undefined`
there even with `[cache] enabled = true`. So `test/caching.test.mjs` runs
against a stand-in `ctx.cache`, and `scripts/check-wrangler.mjs` does not cover
it. The cache itself is verified only in production or a preview deployment.
