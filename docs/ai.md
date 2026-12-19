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

The fields of both differ from model to model; the
[model's page](https://developers.cloudflare.com/workers-ai/models/) lists them.

## Not supported

`run` reads one JSON output. Streamed outputs (`stream: true`) and models that
return images or audio as bytes throw `AIException`, as do inputs that need
something other than JSON. The options argument of `env.AI.run` (AI Gateway
among them) is not exposed.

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
