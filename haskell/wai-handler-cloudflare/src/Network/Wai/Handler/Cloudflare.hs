{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Run a WAI 'Application' on the Cloudflare Workers runtime.
--
-- A thin adapter over "Cloudflare.Workers.Entry": each incoming
-- 'F.Request' becomes a WAI 'Request', and the WAI 'Response' becomes an
-- 'F.Response'. The application module exports its @main@ once:
--
-- @
-- foreign export javascript "workerMain" main :: IO ()
--
-- main :: IO ()
-- main = 'runCloudflareWith' $ \\env -> do
--   key <- Env.var env \"SESSION_KEY\"
--   toWaiAppPlain (App key)
-- @
--
-- See docs/wai-support.md for the supported subset of WAI.
module Network.Wai.Handler.Cloudflare
  ( runCloudflare
  , runCloudflareWith
  , runCloudflareWithScheduled
  , runCloudflareWithQueue
  , applicationHandler
  , WebSocketApp
  , WebSocketAction (..)
  , runCloudflareWithWebSockets
  , contextKey
  , requestContext
  ) where

import           Cloudflare.Workers.Context (Context, waitUntil)
import           Cloudflare.Workers.Entry   (Handlers (..), runWorker,
                                             runWorkerWith)
import           Cloudflare.Workers.Env     (Env)
import qualified Cloudflare.Workers.Scheduled as Scheduled
import qualified Cloudflare.Workers.WebSocket as WebSocket
import qualified Cloudflare.Workers.Fetch   as F
import qualified Cloudflare.Workers.Fetch.Internal as FI
import           Cloudflare.Workers.Internal.FFI (consoleError)
import qualified Cloudflare.Workers.Queue   as Queue
import           Control.Concurrent         (forkIO, newEmptyMVar, putMVar,
                                             takeMVar, tryPutMVar)
import           Control.Exception          (SomeException, displayException,
                                             finally, throwIO, toException, try)
import           Control.Monad              (unless, void)
import qualified Data.ByteString            as B
import qualified Data.ByteString.Builder    as BB
import qualified Data.ByteString.Char8      as BC
import qualified Data.ByteString.Lazy       as BL
import qualified Data.CaseInsensitive       as CI
import           Data.Char                  (toLower)
import           Data.IP                    (IP (..), fromIPv4, toHostAddress6)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import qualified Data.Text.Encoding         as TE
import qualified Data.Vault.Lazy            as Vault
import           Data.Word                  (Word64)
import           Network.HTTP.Types
import           Network.Socket             (SockAddr (..), tupleToHostAddress)
import           Network.Wai
import           Network.Wai.Internal
import           System.IO.Unsafe           (unsafePerformIO)
import           Text.Read                  (readMaybe)

-- | Serve a fixed 'Application'.
runCloudflare :: Application -> IO ()
runCloudflare app = runCloudflareWith (\_ -> pure app)

-- | Build the 'Application' from the Worker's env, once per isolate.
runCloudflareWith :: (Env -> IO Application) -> IO ()
runCloudflareWith mk = runWorker $ \env -> serve <$> mk env

-- | Like 'runCloudflareWith', and also register a cron handler for scheduled
-- events. To combine a cron handler with a queue handler, build a
-- 'Cloudflare.Workers.Entry.Handlers' with 'applicationHandler' and pass it to
-- 'Cloudflare.Workers.Entry.runWorkerWith'.
runCloudflareWithScheduled ::
  (Env -> IO Application) -> (Env -> IO Scheduled.Handler) -> IO ()
runCloudflareWithScheduled mkApp mkScheduled = runWorkerWith $ \env -> do
  app <- mkApp env
  scheduled <- mkScheduled env
  pure Handlers
    { fetchHandler = Just (serve app)
    , scheduledHandler = Just scheduled
    , queueHandler = Nothing
    }

-- | Like 'runCloudflareWith', and also register a queue consumer handler.
runCloudflareWithQueue :: (Env -> IO Application) -> (Env -> IO Queue.Handler) -> IO ()
runCloudflareWithQueue mkApp mkQueue = runWorkerWith $ \env -> do
  app <- mkApp env
  q <- mkQueue env
  pure Handlers
    { fetchHandler = Just (serve app)
    , scheduledHandler = Nothing
    , queueHandler = Just q
    }

-- | The fetch handler for an 'Application', to put in a
-- 'Cloudflare.Workers.Entry.Handlers' record next to any other handlers.
applicationHandler :: Application -> F.Request -> Context -> IO F.Response
applicationHandler = serve

-- | What a 'WebSocketApp' decides for an upgrade request.
data WebSocketAction
  = WebSocketAccept (WebSocket.WebSocket -> IO ())
    -- ^ Accept the upgrade and handle the connection.
  | WebSocketAcceptWith Text (WebSocket.WebSocket -> IO ())
    -- ^ Accept it, selecting a subprotocol the client offered in
    -- @Sec-WebSocket-Protocol@.
  | WebSocketRefuse Response
    -- ^ Refuse the upgrade with an ordinary WAI response (401, 403, ...); no
    -- WebSocket is created.

-- | Decides an upgrade request: the WAI 'Request' (with its 'Context' in the
-- vault) to a 'WebSocketAction'. The handler runs on its own thread for as
-- long as the connection is open; the connection keeps the isolate alive
-- while it is open, and @waitUntil@ keeps it alive for the handler after the
-- client disconnects.
type WebSocketApp = Request -> IO WebSocketAction

-- | Like 'runCloudflareWith', and also handle WebSocket upgrade requests with
-- a 'WebSocketApp'. A request whose @Upgrade@ header is @websocket@ goes to
-- the 'WebSocketApp'; every other request goes to the 'Application'.
runCloudflareWithWebSockets :: (Env -> IO Application) -> (Env -> IO WebSocketApp) -> IO ()
runCloudflareWithWebSockets mkApp mkWebSocket = runWorker $ \env -> do
  app <- mkApp env
  wsApp <- mkWebSocket env
  pure (serveWithWebSockets app wsApp)

serveWithWebSockets :: Application -> WebSocketApp -> F.Request -> Context -> IO F.Response
serveWithWebSockets app wsApp freq ctx
  | isWebSocketUpgrade (F.headers freq) = do
      req <- toWaiRequest freq ctx
      wsApp req >>= \case
        WebSocketRefuse res -> do
          (fres, written) <- fromWaiResponse res
          -- Do not wait for a streamed refusal body here: the writer would
          -- block waiting for a reader that only arrives once this returns.
          waitUntil ctx written
          pure fres
        WebSocketAccept handler -> acceptAndRun req handler Nothing
        WebSocketAcceptWith proto handler
          | subprotocolOffered req proto -> acceptAndRun req handler (Just proto)
          | otherwise ->
              -- RFC 6455: the server may only select a subprotocol the client
              -- offered. Refuse rather than send one the client never asked
              -- for (a browser fails the connection on that).
              pure (F.response 400 [(hContentType, "text/plain; charset=utf-8")] (F.bodyText "websocket: subprotocol not offered\n"))
  | otherwise = serve app freq ctx
  where
    acceptAndRun req handler proto = do
      ws <- WebSocket.accept
      res <- maybe (WebSocket.upgrade ws) (WebSocket.upgradeWith ws) proto
      finished <- newEmptyMVar
      _ <- forkIO $ flip finally (putMVar finished ()) $ do
        r <- try (handler ws)
        case r of
          Right () -> closeQuietly ws 1000 "done"
          Left (e :: SomeException) -> do
            consoleError ("wai-handler-cloudflare: websocket: " <> T.pack (displayException e))
            closeQuietly ws 1011 "internal error"
      waitUntil ctx (takeMVar finished)
      pure res

closeQuietly :: WebSocket.WebSocket -> Int -> Text -> IO ()
closeQuietly ws code reason = void (try (WebSocket.close ws code reason) :: IO (Either SomeException ()))

-- | Whether the request asks to upgrade to a WebSocket: an @Upgrade@ header
-- whose whole value is @websocket@ (case-insensitive). Other values (such as
-- @h2c, websocket@) are left to the 'Application'.
isWebSocketUpgrade :: RequestHeaders -> Bool
isWebSocketUpgrade hs =
  any
    (\(n, v) -> CI.foldCase n == "upgrade" && BC.map toLower (BC.strip v) == "websocket")
    hs

-- | Whether the client offered this subprotocol in @Sec-WebSocket-Protocol@.
-- The header is a comma-separated list of tokens; comparison is exact (RFC
-- 6455 subprotocols are case-sensitive).
subprotocolOffered :: Request -> Text -> Bool
subprotocolOffered req proto =
  let want = TE.encodeUtf8 proto
   in any
        (\(n, v) -> CI.foldCase n == "sec-websocket-protocol" && want `elem` map BC.strip (BC.split ',' v))
        (requestHeaders req)

-- | Where the request's 'Context' is stored in the WAI 'vault'.
contextKey :: Vault.Key Context
contextKey = unsafePerformIO Vault.newKey
{-# NOINLINE contextKey #-}

requestContext :: Request -> Maybe Context
requestContext = Vault.lookup contextKey . vault

serve :: Application -> F.Request -> Context -> IO F.Response
serve app freq ctx = do
  req <- toWaiRequest freq ctx
  -- The Application runs on its own thread and `respond` returns only once a
  -- streamed body is written, as under warp, so the app's finalizers (bracket,
  -- ResourceT) run after the body rather than before it. The response itself
  -- is handed back as soon as `respond` is called; waitUntil keeps the
  -- request alive until the thread, finalizers included, has finished.
  result <- newEmptyMVar
  finished <- newEmptyMVar
  _ <- forkIO $ flip finally (putMVar finished ()) $ do
    r <- try $ app req $ \res -> do
      (fres, written) <- fromWaiResponse res
      void (tryPutMVar result (Right fres))
      written
      pure ResponseReceived
    case r of
      Right ResponseReceived ->
        void (tryPutMVar result (Left (toException (userError "the Application never called respond"))))
      Left (e :: SomeException) -> do
        sent <- tryPutMVar result (Left e)
        unless sent (consoleError ("wai-handler-cloudflare: after respond: " <> T.pack (displayException e)))
  waitUntil ctx (takeMVar finished)
  takeMVar result >>= either throwIO pure

-- ---------------------------------------------------------------------------
-- F.Request -> WAI Request
-- ---------------------------------------------------------------------------

toWaiRequest :: F.Request -> Context -> IO Request
toWaiRequest freq ctx = do
  let (secure, path, query) = splitUrl (F.url freq)
      -- The URL scheme is authoritative on Workers. wai-extra's appearsSecure
      -- (used by Yesod's guessApproot and forceSSL/forceDomain) also trusts
      -- these headers, which a client can set, so drop them: otherwise a
      -- plain-HTTP request with @X-Forwarded-Proto: https@ looks secure.
      hs = filter (not . isForwardedSchemeHeader . fst) (F.headers freq)
  present <- FI.hasBody (F.body freq)
  reader <- F.bodyReader (F.body freq)
  let len = case lookup hContentLength hs >>= contentLength of
        Just n -> KnownLength n
        Nothing
          | present -> ChunkedBody
          | otherwise -> KnownLength 0
  pure
    Request
      { requestMethod = F.method freq
      , httpVersion = http11
        -- ^ Workers does not expose the client's HTTP version.
      , rawPathInfo = path
      , rawQueryString = query
      , requestHeaders = hs
      , isSecure = secure
      , remoteHost = remoteHostFrom hs
      , pathInfo = decodePathSegments path
      , queryString = parseQuery query
      , requestBody = reader
      , vault = Vault.insert contextKey ctx Vault.empty
      , requestBodyLength = len
        -- The Host header, as WAI documents the field. workerd builds
        -- @request.url@ from this same header, so the URL's authority is no
        -- more trustworthy; a fixed approot is what stops a client choosing
        -- the host in generated links (see docs/yesod.md).
      , requestHeaderHost = lookup hHost hs
      , requestHeaderRange = lookup hRange hs
      , requestHeaderReferer = lookup hReferer hs
      , requestHeaderUserAgent = lookup hUserAgent hs
      }

-- | Headers that wai-extra's appearsSecure trusts to override the scheme.
isForwardedSchemeHeader :: CI.CI B.ByteString -> Bool
isForwardedSchemeHeader n =
  CI.foldCase n
    `elem` [ "x-forwarded-proto"
           , "x-forwarded-scheme"
           , "x-forwarded-ssl"
           , "https"
           , "http_x_forwarded_proto"
           , "http_x_forwarded_scheme"
           , "http_x_forwarded_ssl"
           ]

-- | Scheme, path and query (with its leading @?@, or empty) of the
-- absolute, already percent-encoded URL the runtime hands us. The fragment,
-- if any, is dropped first: @request.url@ can carry one for service-binding,
-- self-fetch and test requests, and it is never sent to a server.
splitUrl :: Text -> (Bool, B.ByteString, B.ByteString)
splitUrl u =
  let withoutFragment = T.takeWhile (/= '#') u
      (scheme, rest) = T.breakOn "://" withoutFragment
      afterAuthority = T.dropWhile (/= '/') (T.drop 3 rest)
      (p, q) = T.breakOn "?" afterAuthority
      path = if T.null p then "/" else p
      query = if q == "?" then "" else q
   in (scheme == "https", TE.encodeUtf8 path, TE.encodeUtf8 query)

-- | WAI insists on a 'SockAddr'. Recover the client address from
-- @CF-Connecting-IP@ when it parses as IPv4; otherwise a placeholder.
remoteHostFrom :: RequestHeaders -> SockAddr
remoteHostFrom hs =
  case lookup "cf-connecting-ip" hs >>= readMaybe . BC.unpack of
    -- Through the octets: iproute's toHostAddress assumes the real network's
    -- byte order, which the shim does not share.
    Just (IPv4 a)
      | [w, x, y, z] <- fromIPv4 a ->
          SockAddrInet 0 (tupleToHostAddress (fromIntegral w, fromIntegral x, fromIntegral y, fromIntegral z))
    Just (IPv6 a) -> SockAddrInet6 0 0 (toHostAddress6 a) 0
    _             -> SockAddrInet 0 0

-- | A @Content-Length@ value: ASCII digits only, at most 'maxBound' of
-- 'Word64'.
contentLength :: B.ByteString -> Maybe Word64
contentLength s
  | B.null s || not (BC.all (\c -> c >= '0' && c <= '9') s) = Nothing
  | n > toInteger (maxBound :: Word64) = Nothing
  | otherwise = Just (fromInteger n)
  where
    n = BC.foldl' (\acc c -> acc * 10 + toInteger (fromEnum c - fromEnum '0')) 0 s

-- ---------------------------------------------------------------------------
-- WAI Response -> F.Response
-- ---------------------------------------------------------------------------

-- | The response, and an action that waits until its body is written.
fromWaiResponse :: Response -> IO (F.Response, IO ())
fromWaiResponse = \case
  ResponseBuilder st hs builder ->
    pure (bytesResponse st hs (BB.toLazyByteString builder), pure ())
  ResponseStream st hs withBody
    -- The runtime never reads these bodies, so the writer would never finish.
    | statusCode st `elem` [204, 205, 304] ->
        pure (F.response (statusCode st) hs F.noBody, pure ())
    | otherwise -> do
        done <- newEmptyMVar
        b <- F.bodyStream (\write flush -> withBody write flush `finally` putMVar done ())
        pure (F.response (statusCode st) hs b, takeMVar done)
  ResponseFile{} -> pure (unsupported "responseFile", pure ())
  ResponseRaw{} -> pure (unsupported "responseRaw", pure ())

bytesResponse :: Status -> ResponseHeaders -> BL.ByteString -> F.Response
bytesResponse st hs b = F.response (statusCode st) hs (F.bodyBytes (BL.toStrict b))

unsupported :: Text -> F.Response
unsupported feature =
  F.response
    501
    [(hContentType, "text/plain; charset=utf-8")]
    (F.bodyText ("wai-handler-cloudflare: " <> feature <> " is not supported\n"))
