{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Service bindings: call another Worker in the same account without going
-- out to the internet.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.Service as Service
--
-- other <- Service.service env \"OTHER\"
-- res <- Service.fetch other F.request { F.url = \"https://other/hello\" }
-- @
--
-- See docs/service.md.
module Cloudflare.Workers.Service
  ( Service
  , service
  , fetch
  , ServiceException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO)
import           Control.Monad                   (unless)
import           Data.Text                       (Text)
import qualified Data.Text                       as T

import           Cloudflare.Workers.Env          (Env, EnvException (..))
import qualified Cloudflare.Workers.Fetch.Internal as FI
import           Cloudflare.Workers.Internal     (lookupBinding)
import           Cloudflare.Workers.Internal.FFI

-- | A service binding: a Fetcher for another Worker.
newtype Service = Service JSVal

-- | The binding is not a service binding.
newtype ServiceException = ServiceException {serviceMessage :: Text}
  deriving (Show)

instance Exception ServiceException where
  displayException e = "service: " <> T.unpack (serviceMessage e)

-- | The service binding with this name. Throws 'EnvMissing' if absent and
-- 'ServiceException' if the binding is something else.
service :: Env -> Text -> IO Service
service env name =
  lookupBinding env name >>= \case
    Nothing -> throwIO (EnvMissing name)
    Just v -> do
      isService <- js_isService v
      unless isService (throwIO (ServiceException ("binding " <> name <> " is not a service binding")))
      pure (Service v)

-- | Send a request to the bound Worker and read its response. The request is
-- built like any outgoing 'FI.Request'; the URL's host is not used for
-- routing (service bindings have no host), but its path and query are.
-- Throws 'FI.FetchException' if no response arrives.
fetch :: Service -> FI.Request -> IO FI.Response
fetch (Service s) req = FI.fetchVia s req

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | A service binding is a Fetcher and answers any method name through RPC,
-- so it is recognised by its tag, as the other bindings do in reverse.
foreign import javascript unsafe "Object.prototype.toString.call($1) === '[object Fetcher]'"
  js_isService :: JSVal -> IO Bool
