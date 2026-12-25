{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The Rate Limiting binding.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.RateLimit as RateLimit
--
-- limiter <- RateLimit.rateLimit env \"MY_RATE_LIMITER\"
-- allowed <- RateLimit.limit limiter userId
-- @
--
-- Each Cloudflare location counts separately and the limit is approximate:
-- requests can exceed it while counts sync in the background. See
-- docs/rate-limit.md.
module Cloudflare.Workers.RateLimit
  ( RateLimit
  , rateLimit
  , limit
  , limitWeighted
    -- * Errors
  , RateLimitException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import           Control.Monad                   (unless)
import           Data.Text                       (Text)
import qualified Data.Text                       as T

import           Cloudflare.Workers.Env          (Env, EnvException (..))
import           Cloudflare.Workers.Internal     (lookupBinding)
import           Cloudflare.Workers.Internal.FFI

-- | A Rate Limiting binding.
newtype RateLimit = RateLimit JSVal

-- | A binding that is not a rate limiter, or a rejected call (a @delta@ of 0
-- or less). The message is the runtime's.
newtype RateLimitException = RateLimitException {rateLimitMessage :: Text}
  deriving (Show)

instance Exception RateLimitException where
  displayException e = "rate-limit: " <> T.unpack (rateLimitMessage e)

-- | The Rate Limiting binding with this name. Throws 'EnvMissing' if absent
-- and 'RateLimitException' if the binding is something else.
rateLimit :: Env -> Text -> IO RateLimit
rateLimit env name =
  lookupBinding env name >>= \case
    Nothing -> throwIO (EnvMissing name)
    Just v -> do
      isLimit <- js_isRateLimit v
      unless isLimit (throwIO (RateLimitException ("binding " <> name <> " is not a rate limit")))
      pure (RateLimit v)

-- | Count one unit against @key@: 'True' while the key is under its limit.
-- Sends only @key@, as a runtime that predates @delta@ rejects the option.
limit :: RateLimit -> Text -> IO Bool
limit (RateLimit binding) key = do
  result <- try (awaitJS (js_limit binding (textToJS key)))
  either (throwIO . RateLimitException . jsErrorMessage) pure result

-- | Count @delta@ units against @key@: 'True' while the key is under its
-- limit. The call is allowed while the count is below the limit even if
-- @delta@ takes it past it. A @delta@ of 0 or less throws
-- 'RateLimitException'.
limitWeighted :: RateLimit -> Text -> Int -> IO Bool
limitWeighted (RateLimit binding) key delta = do
  result <- try (awaitJS (js_limitWeighted binding (textToJS key) delta))
  either (throwIO . RateLimitException . jsErrorMessage) pure result

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | A service binding is a Fetcher and answers any method name through RPC,
-- so it is excluded by its tag.
foreign import javascript unsafe "Object.prototype.toString.call($1) !== '[object Fetcher]' && typeof $1 === 'object' && $1 !== null && typeof $1.limit === 'function'"
  js_isRateLimit :: JSVal -> IO Bool

foreign import javascript safe "return (await $1.limit({ key: $2 })).success;"
  js_limit :: JSVal -> JSString -> IO Bool

foreign import javascript safe "return (await $1.limit({ key: $2, delta: $3 })).success;"
  js_limitWeighted :: JSVal -> JSString -> Int -> IO Bool
