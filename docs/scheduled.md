# Cron Triggers

A Worker can run on a schedule as well as on requests. `Cloudflare.Workers.Entry`
and `Network.Wai.Handler.Cloudflare` register a scheduled handler next to the
fetch handler; `Cloudflare.Workers.Scheduled` is what the handler receives.

## Configuring cron triggers

```toml
[triggers]
crons = ["*/5 * * * *"]
```

Cron expressions are UTC. `wrangler dev --test-scheduled` runs the handler
locally (see below).

## Registering a handler

With a WAI or Yesod application, `runCloudflareWithScheduled` takes the
scheduled handler next to the application builder:

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.Scheduled as Scheduled
import           Cloudflare.Workers.Env       (Env)
import           Network.Wai.Handler.Cloudflare (runCloudflareWithScheduled)

main :: IO ()
main = runCloudflareWithScheduled (\_ -> pure app) (\_ -> pure scheduled)
  where
    scheduled :: Scheduled.Handler
    scheduled event ctx = do
      c <- Scheduled.cron event
      t <- Scheduled.scheduledTime event
      Scheduled.noRetry event
      pure ()
```

Without WAI, use `Cloudflare.Workers.Entry.runWorkerWith` with `Handlers`:

```haskell
import           Cloudflare.Workers.Entry   (Handlers (..), runWorkerWith)

main :: IO ()
main = runWorkerWith $ \env ->
  pure Handlers
    { fetchHandler = Just (fetch env)
    , scheduledHandler = Just (scheduled env)
    , queueHandler = Nothing
    }
```

`runScheduled` registers a scheduled handler and no fetch handler.

| Function | Does |
|---|---|
| `cron event` | The cron expression that fired this event. |
| `scheduledTime event` | When it was scheduled to fire, as a `UTCTime` in UTC. |
| `noRetry event` | Tell the runtime not to retry if the handler fails. |

The `Context` passed to a scheduled handler has no client: `waitUntil` works,
and `aborted` is always `False`.

## Failures

An exception in the scheduled handler is logged to `console.error` with
`cloudflare-workers: unhandled exception in scheduled event`, and the event is
reported as failed, so Cloudflare retries it unless `noRetry` was called.

## Local development and testing

`wrangler dev --test-scheduled` exposes the handler at
`GET /__scheduled?cron=<url-encoded cron expression>`. `scripts/check-wrangler.mjs`
starts test-worker that way and checks that `/__scheduled?cron=*/5+*+*+*+*`
records the cron expression and a UTC time (`/scheduled/state`), and that a
failing handler fails the trigger and is logged. `test/scheduled.test.mjs` calls
`worker.scheduled(controller, env, ctx)` directly under Node for the same
handler, plus a Worker without a scheduled handler.
