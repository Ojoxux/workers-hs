# Workers AI

`Cloudflare.Workers.AI` (`haskell/cloudflare-workers`) is a binding for
[Workers AI](https://developers.cloudflare.com/workers-ai/), which runs models
on Cloudflare's network. No API token is involved: the binding is the
authorization.

## Configuring a binding

`binding` is the name passed to `ai`:

```toml
[ai]
binding = "AI"
```

## Usage

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.AI  as AI
import           Cloudflare.Workers.Env (Env)
import           Data.Aeson             (Value, object, (.=))
import           Data.Text              (Text)

example :: Env -> IO Value
example env = do
  binding <- AI.ai env "AI"
  AI.run binding "@cf/openai/gpt-oss-120b" $
    object
      [ "messages" .= [object ["role" .= ("user" :: Text), "content" .= ("Hello" :: Text)]]
      , "max_tokens" .= (1024 :: Int)
      ]
```

| Function | Does |
|---|---|
| `ai env name` | The binding with that name. Throws `EnvMissing` if absent and `AIException` if it is not Workers AI. |
| `run binding model input` | Runs a model. The input is any `ToJSON` type and the output any `FromJSON` type. |
| `runWith binding model opts input` | `run` with `RunOptions`: an AI Gateway (`runGateway`, a `GatewayOptions`) and `runTags`. |
| `runStream binding model input` | Runs a model and returns its streamed output as a `Cloudflare.Workers.Fetch.Body`; the caller must put `"stream" .= True` in the input. Read it with `F.bodyReader` or `F.bytes`. |
| `runStreamWith binding model opts input` | `runStream` with `RunOptions`. |

The fields of input and output differ from model to model; the
[model's page](https://developers.cloudflare.com/workers-ai/models/) lists them.

## Streaming

Text generation models stream server-sent events when the input has
`"stream" .= True`:

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.AI    as AI
import           Cloudflare.Workers.Env   (Env)
import qualified Cloudflare.Workers.Fetch as F
import           Data.Aeson               (object, (.=))
import           Data.Text                (Text)

streamed :: Env -> IO Text
streamed env = do
  binding <- AI.ai env "AI"
  body <- AI.runStream binding "@cf/openai/gpt-oss-120b" $
    object
      [ "messages" .= [object ["role" .= ("user" :: Text), "content" .= ("Hello" :: Text)]]
      , "stream" .= True
      ]
  F.text body
```

`F.bodyReader body` reads the stream chunk by chunk as it arrives. An output
that is not a stream throws `AIException`.

## AI Gateway options

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.AI  as AI
import           Cloudflare.Workers.Env (Env)
import           Data.Aeson             (Value, object, (.=))
import           Data.Text              (Text)

gatewayRun :: Env -> IO Value
gatewayRun env = do
  binding <- AI.ai env "AI"
  let messages = [object ["role" .= ("user" :: Text), "content" .= ("Hello" :: Text)]]
  AI.runWith binding "@cf/openai/gpt-oss-120b"
    AI.defaultRunOptions
      { AI.runGateway = Just (AI.defaultGatewayOptions "my-gateway") {AI.gatewaySkipCache = True}
      , AI.runTags = ["checkout"]
      }
    (object ["messages" .= messages])
```

`GatewayOptions` has `gatewayId`, `gatewayCacheKey`, `gatewayCacheTtl`
(seconds) and `gatewaySkipCache`; `defaultGatewayOptions` sets only the id.

## Not supported

`run` reads one JSON output. A model that returns an image or audio as bytes
throws `AIException`, as do inputs that need something other than JSON.
`returnRawResponse`, `websocket`, batch (`queueRequest`) and the WebSocket
output of `env.AI.run` are not exposed, nor are the gateway options
`metadata`, `collectLog`, `eventId`, `requestTimeoutMs` and `retries`, or the
run options `extraHeaders` and `signal`.

## Errors

`AIException` carries the runtime's message for whatever Workers AI refuses (an
unknown model, an invalid input, the daily allocation used up), and aeson's
message for an output that does not decode to the requested type.

## Local development and testing

Workers AI has no local simulation: under `wrangler dev` the binding calls
Cloudflare, needs a login and
[counts as usage](https://developers.cloudflare.com/workers-ai/platform/pricing/).
So `test/ai.test.mjs` runs against a stand-in binding, and
`scripts/check-wrangler.mjs` does not cover it.
