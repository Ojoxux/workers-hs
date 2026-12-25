{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Workers AI.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.AI as AI
--
-- model <- AI.ai env \"AI\"
-- AI.run model \"\@cf\/openai\/gpt-oss-120b\" (object [\"messages\" .= messages])
-- @
--
-- Inputs and outputs differ from model to model, so both are JSON: see the
-- model's page for their fields. 'runStream' returns a model's streamed
-- output; 'runWith' passes AI Gateway options. See docs/ai.md.
module Cloudflare.Workers.AI
  ( AI
  , ai
  , run
  , runWith
  , runStream
  , runStreamWith
    -- * Options
  , RunOptions (..)
  , defaultRunOptions
  , GatewayOptions (..)
  , defaultGatewayOptions
    -- * Errors
  , AIException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import           Control.Monad                   (unless)
import           Data.Aeson                      (FromJSON, ToJSON (..),
                                                  object, (.=))
import qualified Data.Aeson                      as A
import qualified Data.ByteString.Lazy            as BL
import           Data.Text                       (Text)
import qualified Data.Text                       as T
import qualified Data.Text.Encoding              as TE

import           Cloudflare.Workers.Env          (Env, EnvException (..))
import           Cloudflare.Workers.Fetch.Internal (Body (..))
import           Cloudflare.Workers.Internal     (lookupBinding)
import           Cloudflare.Workers.Internal.FFI

-- | A Workers AI binding.
newtype AI = AI JSVal

-- | What Workers AI refused (an unknown model, an invalid input, the daily
-- allocation used up), a binding that is not Workers AI, or an output that is
-- not JSON or does not decode. The message is the runtime's, or aeson's.
newtype AIException = AIException {aiMessage :: Text}
  deriving (Show)

instance Exception AIException where
  displayException e = "ai: " <> T.unpack (aiMessage e)

-- | AI Gateway options for 'runWith' and 'runStreamWith'.
data GatewayOptions = GatewayOptions
  { gatewayId :: Text
    -- ^ The AI Gateway to route the request through.
  , gatewayCacheKey :: Maybe Text
  , gatewayCacheTtl :: Maybe Int
    -- ^ How long to cache the response, in seconds.
  , gatewaySkipCache :: Bool
  }
  deriving (Eq, Show)

-- | 'GatewayOptions' with only the id set.
defaultGatewayOptions :: Text -> GatewayOptions
defaultGatewayOptions gid = GatewayOptions gid Nothing Nothing False

instance ToJSON GatewayOptions where
  toJSON g =
    object $
      ["id" .= gatewayId g]
        ++ ["cacheKey" .= k | Just k <- [gatewayCacheKey g]]
        ++ ["cacheTtl" .= t | Just t <- [gatewayCacheTtl g]]
        ++ ["skipCache" .= True | gatewaySkipCache g]

-- | Options for 'runWith' and 'runStreamWith'.
data RunOptions = RunOptions
  { runGateway :: Maybe GatewayOptions
  , runTags :: [Text]
    -- ^ Tags to group requests in the dashboard (up to 5).
  }
  deriving (Eq, Show)

-- | No gateway and no tags.
defaultRunOptions :: RunOptions
defaultRunOptions = RunOptions Nothing []

instance ToJSON RunOptions where
  toJSON o =
    object $
      ["gateway" .= g | Just g <- [runGateway o]]
        ++ ["tags" .= ts | let ts = runTags o, not (null ts)]

-- | The Workers AI binding with this name. Throws 'EnvMissing' if absent and
-- 'AIException' if the binding is something else.
ai :: Env -> Text -> IO AI
ai env name =
  lookupBinding env name >>= \case
    Nothing -> throwIO (EnvMissing name)
    Just v -> do
      isAI <- js_isAI v
      unless isAI (throwIO (AIException ("binding " <> name <> " is not Workers AI")))
      pure (AI v)

-- | Run a model on an input and decode its output. The output is read whole:
-- a stream (@stream: true@, or a model that returns an image or audio as
-- bytes) throws 'AIException'; use 'runStream' for a stream.
run :: (ToJSON input, FromJSON output) => AI -> Text -> input -> IO output
run binding model = runWith binding model defaultRunOptions

-- | 'run' with 'RunOptions' (AI Gateway routing and tags).
runWith :: (ToJSON input, FromJSON output) => AI -> Text -> RunOptions -> input -> IO output
runWith (AI binding) model opts input = do
  let json = encode input
      options = encode opts
  result <- try (awaitJS (js_run binding (textToJS model) (textToJS json) (textToJS options)))
  raw <- either (throwIO . AIException . jsErrorMessage) (pure . textFromJS) result
  either (throwIO . AIException . T.pack) pure (A.eitherDecodeStrict (TE.encodeUtf8 raw))

-- | Run a model and return its streamed output (server-sent events for text
-- generation models). The input is passed through unchanged, so the caller
-- must include @\"stream\" .= True@; without it a text model runs to
-- completion and the output is not a stream, which throws 'AIException'.
-- Read the result with "Cloudflare.Workers.Fetch":
-- 'Cloudflare.Workers.Fetch.bodyReader' or 'Cloudflare.Workers.Fetch.bytes'.
runStream :: ToJSON input => AI -> Text -> input -> IO Body
runStream binding model = runStreamWith binding model defaultRunOptions

-- | 'runStream' with 'RunOptions'.
runStreamWith :: ToJSON input => AI -> Text -> RunOptions -> input -> IO Body
runStreamWith (AI binding) model opts input = do
  let json = encode input
      options = encode opts
  result <- try (awaitJS (js_runStream binding (textToJS model) (textToJS json) (textToJS options)))
  case result of
    Left (e :: JSError) -> throwIO (AIException (jsErrorMessage e))
    Right v -> pure (JSBody v)

encode :: ToJSON a => a -> Text
encode = TE.decodeUtf8 . BL.toStrict . A.encode

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | R2, D1 and KV have no @run@ of their own; a D1 statement does, but is not
-- a binding. A service binding is a Fetcher and answers any method name
-- through RPC, so it is excluded by its tag.
foreign import javascript unsafe "Object.prototype.toString.call($1) !== '[object Fetcher]' && typeof $1 === 'object' && $1 !== null && typeof $1.run === 'function'"
  js_isAI :: JSVal -> IO Bool

-- | A stream would serialize as @{}@, so it is refused here.
foreign import javascript safe "const r = await $1.run($2, JSON.parse($3), JSON.parse($4)); if (r instanceof ReadableStream || r instanceof Response || ArrayBuffer.isView(r) || r instanceof ArrayBuffer) { if (r instanceof ReadableStream) await r.cancel(); throw new TypeError('the output is not JSON'); } return JSON.stringify(r ?? null);"
  js_run :: JSVal -> JSString -> JSString -> JSString -> IO JSString

-- | The stream is wrapped in a Response so that Cloudflare.Workers.Fetch's
-- Body can read it (@bodyReader@, @bytes@, @text@).
foreign import javascript safe "const r = await $1.run($2, JSON.parse($3), JSON.parse($4)); if (!(r instanceof ReadableStream)) throw new TypeError('the output is not a stream'); return new Response(r);"
  js_runStream :: JSVal -> JSString -> JSString -> JSString -> IO JSVal
