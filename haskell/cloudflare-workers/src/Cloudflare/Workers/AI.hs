{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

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
-- model's page for their fields. See docs/ai.md.
module Cloudflare.Workers.AI
  ( AI
  , ai
  , run
    -- * Errors
  , AIException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import           Control.Monad                   (unless)
import           Data.Aeson                      (FromJSON, ToJSON)
import qualified Data.Aeson                      as A
import qualified Data.ByteString.Lazy            as BL
import           Data.Text                       (Text)
import qualified Data.Text                       as T
import qualified Data.Text.Encoding              as TE

import           Cloudflare.Workers.Env          (Env, EnvException (..))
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
-- bytes) throws 'AIException'.
run :: (ToJSON input, FromJSON output) => AI -> Text -> input -> IO output
run (AI binding) model input = do
  let json = TE.decodeUtf8 (BL.toStrict (A.encode input))
  result <- try (awaitJS (js_run binding (textToJS model) (textToJS json)))
  raw <- either (throwIO . AIException . jsErrorMessage) (pure . textFromJS) result
  either (throwIO . AIException . T.pack) pure (A.eitherDecodeStrict (TE.encodeUtf8 raw))

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | R2, D1 and KV have no @run@ of their own; a D1 statement does, but is not
-- a binding. A service binding is a Fetcher and answers any method name
-- through RPC, so it is excluded by its tag.
foreign import javascript unsafe "Object.prototype.toString.call($1) !== '[object Fetcher]' && typeof $1 === 'object' && $1 !== null && typeof $1.run === 'function'"
  js_isAI :: JSVal -> IO Bool

-- | A stream would serialize as @{}@, so it is refused here.
foreign import javascript safe "const r = await $1.run($2, JSON.parse($3)); if (r instanceof ReadableStream || r instanceof Response || ArrayBuffer.isView(r) || r instanceof ArrayBuffer) { if (r instanceof ReadableStream) await r.cancel(); throw new TypeError('the output is not JSON'); } return JSON.stringify(r ?? null);"
  js_run :: JSVal -> JSString -> JSString -> IO JSString
