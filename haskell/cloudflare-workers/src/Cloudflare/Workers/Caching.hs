{-# LANGUAGE OverloadedStrings #-}

-- | Workers Caching: the edge cache in front of a Worker, and its programmatic
-- purge and invalidate.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.Caching as Caching
-- @
--
-- Different from "Cloudflare.Workers.Cache": the Cache API (@caches.default@)
-- is a store the Worker reads and writes itself, while Workers Caching caches
-- the Worker's own responses before the Worker runs, driven by their
-- @Cache-Control@ headers. Enable it in @wrangler.toml@:
--
-- @
-- [cache]
-- enabled = true
-- @
--
-- See docs/workers-cache.md.
module Cloudflare.Workers.Caching
  ( purge
  , invalidate
    -- * Options and results
  , PurgeOptions (..)
  , defaultPurgeOptions
  , PurgeResult (..)
  , PurgeError (..)
    -- * Errors
  , CachingException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import           Data.Aeson                      (FromJSON (..), ToJSON (..),
                                                  object, withObject, (.:),
                                                  (.:?), (.=), (.!=))
import qualified Data.Aeson                      as A
import qualified Data.ByteString.Lazy            as BL
import           Data.Text                       (Text)
import qualified Data.Text                       as T
import qualified Data.Text.Encoding              as TE

import           Cloudflare.Workers.Internal     (Context (..))
import           Cloudflare.Workers.Internal.FFI

-- | Which cached responses to select: by tag (the response's @Cache-Tag@
-- header), by path prefix, or everything. The fields are unioned, not
-- intersected. @purgeEverything@ must be used on its own.
data PurgeOptions = PurgeOptions
  { purgeTags :: [Text]
  , purgePathPrefixes :: [Text]
  , purgeEverything :: Bool
  }
  deriving (Eq, Show)

-- | Select nothing; set at least one field.
defaultPurgeOptions :: PurgeOptions
defaultPurgeOptions = PurgeOptions [] [] False

instance ToJSON PurgeOptions where
  toJSON o =
    object $
      [ "tags" .= purgeTags o | not (null (purgeTags o)) ]
        ++ [ "pathPrefixes" .= purgePathPrefixes o | not (null (purgePathPrefixes o)) ]
        ++ [ "purgeEverything" .= True | purgeEverything o ]

-- | One error in a 'PurgeResult': the runtime's code and message.
data PurgeError = PurgeError
  { purgeErrorCode :: Int
  , purgeErrorMessage :: Text
  }
  deriving (Eq, Show)

instance FromJSON PurgeError where
  parseJSON = withObject "PurgeError" $ \o ->
    PurgeError <$> o .: "code" <*> o .: "message"

-- | Whether the purge or invalidate was accepted; when it was not,
-- @errors@ says why (for example, it was rate-limited).
data PurgeResult = PurgeResult
  { purgeSuccess :: Bool
  , purgeErrors :: [PurgeError]
  }
  deriving (Eq, Show)

instance FromJSON PurgeResult where
  parseJSON = withObject "PurgeResult" $ \o ->
    PurgeResult <$> o .: "success" <*> o .:? "errors" .!= []

-- | Workers Caching refused the call outright: @ctx.cache@ is missing (under
-- @wrangler dev@ or when the Worker does not have Workers Caching), or the
-- runtime rejected the options. The message is the runtime's. A purge that
-- runs but fails is a 'PurgeResult' with 'purgeSuccess' @False@, not an
-- exception.
newtype CachingException = CachingException {cachingMessage :: Text}
  deriving (Show)

instance Exception CachingException where
  displayException e = "caching: " <> T.unpack (cachingMessage e)

-- | Delete the cached responses matching the options, so the next request is
-- a miss. Scoped to the Worker's entrypoint that called it.
purge :: Context -> PurgeOptions -> IO PurgeResult
purge = call js_purge

-- | Keep the cached responses matching the options but mark them stale, so
-- the next request revalidates with the Worker (a conditional request built
-- from the stored @ETag@ or @Last-Modified@). Answer @304@ to keep the stored
-- body, or a @200@ to replace it. Scoped to the Worker's entrypoint that
-- called it.
invalidate :: Context -> PurgeOptions -> IO PurgeResult
invalidate = call js_invalidate

call :: (JSVal -> JSString -> IO JSString) -> Context -> PurgeOptions -> IO PurgeResult
call f (Context ctx _) opts = do
  let json = TE.decodeUtf8 (BL.toStrict (A.encode opts))
  result <- try (awaitJS (f ctx (textToJS json)))
  raw <- either (throwIO . CachingException . jsErrorMessage) (pure . textFromJS) result
  either (throwIO . CachingException . T.pack) pure (A.eitherDecodeStrict (TE.encodeUtf8 raw))

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | ctx.cache is missing under wrangler dev and when Workers Caching is off.
foreign import javascript safe "if ($1.cache === undefined) throw new TypeError('this Worker has no ctx.cache (Workers Caching is not available)'); return JSON.stringify(await $1.cache.purge(JSON.parse($2)));"
  js_purge :: JSVal -> JSString -> IO JSString

foreign import javascript safe "if ($1.cache === undefined) throw new TypeError('this Worker has no ctx.cache (Workers Caching is not available)'); return JSON.stringify(await $1.cache.invalidate(JSON.parse($2)));"
  js_invalidate :: JSVal -> JSString -> IO JSString
