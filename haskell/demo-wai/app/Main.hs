{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The Stage 1 demo: a bare WAI 'Application', no Yesod involved.
--
-- @\/@ returns the fixed string the PoC is measured against. The other routes
-- exercise the parts of the bridge that a fixed string cannot:
--
-- * @\/echo@ dumps the 'Request' the handler built, including the body
-- * @\/stream@ answers with 'responseStream'
-- * @\/ctx@ reports whether the ExecutionContext reached the vault
module Main (main) where

import qualified Data.ByteString.Builder        as BB
import qualified Data.ByteString.Lazy           as BL
import qualified Data.CaseInsensitive           as CI
import           Network.HTTP.Types             (status200)
import           Network.Wai
import           Data.Maybe                     (isJust)
import qualified Cloudflare.Workers.Scheduled   as Scheduled
import           Network.Wai.Handler.Cloudflare (requestContext,
                                                 runCloudflareWithScheduled)

-- | A wasm reactor module has no entry point of its own, so @main@ has to be
-- exported explicitly for the JavaScript side to call it once after
-- instantiation. This is the only wasm-specific line an application needs.
--
-- The name must not collide with a symbol the RTS already declares: @hs_main@,
-- for one, is taken by @rts\/Main.h@ and fails at the C compilation step.
foreign export javascript "workerMain" main :: IO ()

app :: Application
app req respond = case pathInfo req of
  [] ->
    respond $
      responseLBS
        status200
        [("Content-Type", "text/plain")]
        "Hello from WAI on Cloudflare Workers"
  ["stream"] ->
    respond $ responseStream status200 [("Content-Type", "text/plain")] $
      \write flush -> do
        write (BB.stringUtf8 "chunk one\n")
        flush
        write (BB.stringUtf8 "chunk two\n")
  ["ctx"] ->
    respond $
      responseLBS
        status200
        [("Content-Type", "text/plain")]
        (if isJust (requestContext req) then "context: yes" else "context: no")
  _ -> do
    body <- strictRequestBody req
    respond $
      responseBuilder status200 [("Content-Type", "text/plain")] (describe req body)

-- | Dump the fields of the WAI 'Request' that this handler populates.
describe :: Request -> BL.ByteString -> BB.Builder
describe req body =
  mconcat
    [ line "requestMethod" (BB.byteString (requestMethod req))
    , line "httpVersion" (BB.stringUtf8 (show (httpVersion req)))
    , line "rawPathInfo" (BB.byteString (rawPathInfo req))
    , line "pathInfo" (BB.stringUtf8 (show (pathInfo req)))
    , line "rawQueryString" (BB.byteString (rawQueryString req))
    , line "queryString" (BB.stringUtf8 (show (queryString req)))
    , line "isSecure" (BB.stringUtf8 (show (isSecure req)))
    , line "remoteHost" (BB.stringUtf8 (show (remoteHost req)))
    , line "requestHeaderHost" (BB.stringUtf8 (show (requestHeaderHost req)))
    , line "bodyLength" (BB.stringUtf8 (show (BL.length body)))
    , line "requestBodyLength" (BB.stringUtf8 (show (requestBodyLength req)))
    , line "body" (BB.lazyByteString body)
    , BB.stringUtf8 "requestHeaders:\n"
    , mconcat
        [ mconcat
            [ BB.stringUtf8 "  "
            , BB.byteString (CI.original name)
            , BB.stringUtf8 ": "
            , BB.byteString value
            , BB.charUtf8 '\n'
            ]
        | (name, value) <- requestHeaders req
        ]
    ]
  where
    line label value =
      mconcat [BB.stringUtf8 label, BB.stringUtf8 ": ", value, BB.charUtf8 '\n']

main :: IO ()
main = runCloudflareWithScheduled (\_ -> pure app) (\_ -> pure scheduled)
  where
    -- Cron events are accepted and do nothing in the demo.
    scheduled :: Scheduled.Handler
    scheduled _ _ = pure ()
