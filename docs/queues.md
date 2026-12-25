# Queues

`Cloudflare.Workers.Queue` (`haskell/cloudflare-workers`) covers both sides of
[Cloudflare Queues](https://developers.cloudflare.com/queues/): a producer
binding that sends messages, and a queue handler that consumes batches.

## Configuring bindings

```toml
[[queues.producers]]
binding = "QUEUE"
queue = "my-queue"

[[queues.consumers]]
queue = "my-queue"
```

A Worker can be only a producer, only a consumer, or both.

## Producing

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.Queue as Queue
import           Cloudflare.Workers.Env   (Env)

-- Send one JSON message.
enqueue :: Env -> IO ()
enqueue env = do
  q <- Queue.queue env "QUEUE"
  Queue.send q (object ["kind" .= ("welcome" :: Text), "userId" .= (42 :: Int)])

-- Send a batch, the second message delayed by 30 seconds.
enqueueBatch :: Env -> IO ()
enqueueBatch env = do
  q <- Queue.queue env "QUEUE"
  Queue.sendBatch q
    [ Queue.BatchMessage (object ["n" .= (1 :: Int)]) Nothing
    , Queue.BatchMessage (object ["n" .= (2 :: Int)]) (Just 30)
    ]
```

| Function | Does |
|---|---|
| `queue env name` | The producer binding with that name. Throws `EnvMissing` if absent and `QueueException` if it is not a queue. |
| `send q body` | Sends one JSON message (`body` is any `ToJSON` value). |
| `sendWith q opts body` | The same with `sendDelaySeconds` (0 to 86400). |
| `sendBatch q msgs` | Sends up to 100 messages, each a `BatchMessage body` with an optional per-message delay. |
| `sendBatchWith q delay msgs` | The same with a batch-wide `delaySeconds`. |
| `metrics q` | `QueueMetrics`: `backlogCount`, `backlogBytes`, `oldestMessageTimestamp`. |

Bodies are JSON (the default content type). A body over the queue's limits
(128 KB each, 256 KB per batch) throws `QueueException` with the runtime's
message.

## Consuming

Register a `Queue.Handler` with `Cloudflare.Workers.Entry.runWorkerWith`
(or `runQueue` for a Worker with no fetch handler). A WAI or Yesod application
uses `runCloudflareWithQueue` from `Network.Wai.Handler.Cloudflare`, which
takes the queue handler next to the application builder; to combine a queue
handler with a cron handler, build `Handlers` with `applicationHandler` and
pass it to `runWorkerWith`.

```haskell
import qualified Cloudflare.Workers.Queue as Queue
import           Cloudflare.Workers.Entry (Handlers (..), runWorkerWith)

main :: IO ()
main = runWorkerWith $ \env ->
  pure Handlers
    { fetchHandler = Just (fetch env)
    , scheduledHandler = Nothing
    , queueHandler = Just consume
    }

consume :: Queue.Handler
consume batch _ctx = do
  messages <- Queue.batchMessages batch
  mapM_ handle messages
  where
    handle m = do
      body <- Queue.messageBody m :: IO Value
      process body
      Queue.ack m
```

| Function | Does |
|---|---|
| `batchQueue batch` | The queue's name. |
| `batchMessages batch` | The `Message`s in the batch. |
| `messageId m`, `messageTimestamp m`, `messageAttempts m` | Id, send time (UTC), delivery attempts. |
| `messageBody m` | Decodes the JSON body; a body that is not JSON (bytes or a v8 message) or does not decode throws `QueueException`. |
| `ack m` / `retry m` / `retryDelay m seconds` | Ack or retry one message. |
| `ackAll batch` / `retryAll batch` / `retryAllDelay batch seconds` | Ack or retry the whole batch. |

Returning normally acks every message not already marked with `ack` or
`retry`: a message marked `retry` is redelivered, and one marked `ack` is not.
An exception is logged (`unhandled exception in queue event`) and rethrown,
so Cloudflare fails the batch and redelivers the messages not already acked.
`ackAll` and `retryAll` apply to the whole batch regardless. `waitUntil` works
on the `Context` passed to the handler.

## Local development and testing

`wrangler dev` simulates the producer and invokes the consumer for messages
sent locally, so `scripts/check-wrangler.mjs` tests them together against
`test/wrangler.toml`: send one message and see it in the consumer
(`/queue/received`), a delayed message, a batch of two, and `metrics`.
`test/queue.test.mjs` covers the encoding, decoding, ack/retry and error paths
against stand-in bindings under Node.
