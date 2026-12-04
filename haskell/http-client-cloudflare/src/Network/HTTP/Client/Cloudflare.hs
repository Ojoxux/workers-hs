{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | An http-client 'Manager' for Cloudflare Workers.
--
-- Workers has no sockets, so the usual managers cannot connect. This one
-- replaces the connection: it buffers the HTTP/1.1 request http-client
-- writes, sends it with the Workers @fetch@ API on the first read, and hands
-- the response back as HTTP/1.1 bytes. TLS is fetch's job, so no @tls@
-- package or certificate store is involved.
--
-- @
-- manager <- newFetchManager
-- res <- httpLbs request manager
-- @
--
-- Redirects are not followed by fetch: http-client follows them itself, with
-- its own redirect count and cookie handling. When a redirect leads to a
-- different origin (scheme, host or port), @Authorization@,
-- @Proxy-Authorization@ and @Cookie@ are removed from the request, as fetch
-- would remove @Authorization@; see
-- "Network.HTTP.Client.Cloudflare.Redirect". To keep them, set
-- 'managerModifyRequest' to @pure@. A response body is decoded by fetch, so
-- Content-Encoding is removed before http-client sees it.
--
-- A fetch that yields no usable response (no response at all, or a body that
-- fails part-way through reading, whose message then says "while reading the
-- response body") surfaces as @HttpExceptionRequest _ (ConnectionFailure _)@.
-- So does a request fetch refuses before sending (an invalid header value,
-- for one), which cannot be told apart from a network failure. A request the
-- bridge cannot send (malformed, too large, using @Expect: 100-continue@, or
-- a GET or HEAD with a body) surfaces as
-- @HttpExceptionRequest _ (InternalException _)@ with the reason in the
-- message.
--
-- Proxies are not supported. Environment proxy variables are ignored, and a
-- proxy set explicitly with 'managerSetProxy' is refused with
-- @InternalException@ ("does not support proxies") for http and https
-- URLs alike.
module Network.HTTP.Client.Cloudflare
  ( newFetchManager
  , fetchManagerSettings
  ) where

import qualified Cloudflare.Workers.Fetch             as F
import           Control.Exception                    (Handler (..), IOException,
                                                       catch, catches, throwIO,
                                                       toException)
import qualified Data.ByteString                      as B
import qualified Data.ByteString.Builder              as BB
import qualified Data.ByteString.Char8                as BC
import qualified Data.ByteString.Lazy                 as BL
import qualified Data.CaseInsensitive                 as CI
import           Data.IORef                           (modifyIORef', newIORef,
                                                       readIORef, writeIORef)
import qualified Data.Text.Encoding                   as TE
import           Network.HTTP.Client                  (HttpException (..),
                                                       HttpExceptionContent (..),
                                                       Manager, defaultManagerSettings,
                                                       managerSetProxy, newManager,
                                                       noProxy)
import           Network.HTTP.Client.Internal         (Connection, ManagerSettings (..),
                                                       makeConnection, throwHttp)

import           Network.HTTP.Client.Cloudflare.Redirect (prepareRedirectForFetch, stripRedirectWireHeaders)
import           Network.HTTP.Client.Cloudflare.Wire

newFetchManager :: IO Manager
newFetchManager = newManager fetchManagerSettings

-- | 'defaultManagerSettings' with the connection factories replaced and
-- proxies disabled (environment proxy variables are ignored; an explicit
-- proxy is refused). Fetch failures are wrapped as 'ConnectionFailure',
-- bridge errors as 'InternalException'. 'managerModifyRequest' is
-- 'prepareRedirectForFetch'; to add your own modification,
-- compose it before that one (@yours >=> managerModifyRequest fetchManagerSettings@).
fetchManagerSettings :: ManagerSettings
fetchManagerSettings =
  managerSetProxy noProxy $
    defaultManagerSettings
      { managerRawConnection = pure (\_ host port -> fetchConnection "http" host port)
      , managerTlsConnection = pure (\_ host port -> fetchConnection "https" host port)
      -- An https URL through a proxy never reaches the factories above; it
      -- asks for a CONNECT tunnel here. Thrown as InternalException directly:
      -- http-client reports a plain IOException from a connection factory as
      -- ConnectionFailure.
      , managerTlsProxyConnection =
          pure (\_ _ _ _ _ _ -> throwHttp (InternalException (toException (userError "http-client-cloudflare does not support proxies"))))
      , managerModifyRequest = prepareRedirectForFetch
      , managerWrapException = \req action ->
          action
            `catches` [ Handler (\(e :: F.FetchException) -> throwIO (HttpExceptionRequest req (ConnectionFailure (toException e))))
                      , Handler (\(e :: IOException) -> throwIO (HttpExceptionRequest req (InternalException (toException e))))
                      ]
      }

-- | A one-shot connection: writes accumulate, the first read performs the
-- fetch and returns the whole response, later reads return EOF.
fetchConnection :: B.ByteString -> String -> Int -> IO Connection
fetchConnection scheme host port = do
  written <- newIORef mempty
  answered <- newIORef False
  let write bs = modifyIORef' written (<> BB.byteString bs)
      readConn =
        readIORef answered >>= \case
          True -> pure B.empty
          False -> do
            writeIORef answered True
            raw <- BL.toStrict . BB.toLazyByteString <$> readIORef written
            wire <- either (\why -> ioError (userError ("http-client-cloudflare: " <> why))) pure (parseRequest raw)
            -- fetch refuses these too, but its TypeError would look like a
            -- network failure; this request can never succeed.
            if wrMethod wire `elem` ["GET", "HEAD"] && not (B.null (wrBody wire))
              then ioError (userError "http-client-cloudflare: fetch does not allow a body on GET or HEAD")
              else pure ()
            let req = toFetchRequest scheme host port wire
                asFetchException e = throwIO (F.FetchException (F.url req) e)
            -- fetch reports a missing response as FetchException, and a
            -- request it refuses before sending as JSError. A body that fails
            -- part-way is a JSError too, marked so it can be told apart. All
            -- of them mean no usable response, so they are reported the same
            -- way.
            res <- F.fetch req `catch` asFetchException
            body <-
              F.bytes (F.responseBody res)
                `catch` \e -> asFetchException e {F.jsErrorMessage = "while reading the response body: " <> F.jsErrorMessage e}
            pure (renderResponse (wrMethod wire) (F.status res) (F.statusText res) (F.responseHeaders res) body)
  makeConnection readConn write (pure ())

toFetchRequest :: B.ByteString -> String -> Int -> WireRequest -> F.Request
toFetchRequest scheme host port wire =
  F.request
    { F.method = wrMethod wire
    , F.url = TE.decodeLatin1 (scheme <> "://" <> BC.pack host <> portPart <> encodeTarget (wrTarget wire))
    , F.headers = filter (not . notForwarded . fst) (stripRedirectWireHeaders (wrHeaders wire))
    , F.body = if B.null (wrBody wire) then F.noBody else F.bodyBytes (wrBody wire)
      -- http-client follows redirects itself (its own count, cookies and
      -- connections), so fetch must hand the 3xx back.
    , F.redirect = F.Manual
    }
  where
    portPart
      | (scheme, port) `elem` [("https", 443), ("http", 80)] = ""
      | otherwise = ":" <> BC.pack (show port)
    -- Hop-by-hop and fetch-owned headers. http-client always adds Host and
    -- Accept-Encoding; fetch decides both itself.
    notForwarded k =
      CI.foldedCase k
        `elem` [ "host", "content-length", "transfer-encoding", "connection", "keep-alive"
               , "accept-encoding", "expect", "te", "upgrade", "proxy-connection" ]
