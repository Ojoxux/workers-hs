{-# LANGUAGE OverloadedStrings #-}

-- | Exercise http-client's redirect and cookie handling in memory, through
-- the same serialized header filter used by the Fetch bridge.
module RedirectPolicy (redirectPolicyChecks) where

import           Data.IORef                               (modifyIORef', newIORef, readIORef)
import           Data.Text                                (Text)
import           Data.Time.Clock                          (addUTCTime, getCurrentTime)
import           Network.HTTP.Client                      (Cookie (..), cookieJar, createCookieJar,
                                                          defaultRequest, host, requestHeaders,
                                                          shouldStripHeaderOnRedirect,
                                                          shouldStripHeaderOnRedirectIfOnDifferentHostOnly)
import           Network.HTTP.Client.Cloudflare.Redirect   (prepareRedirectForFetch, stripRedirectWireHeaders)
import           Network.HTTP.Client.Cloudflare.Wire       (parseRequest, wrHeaders)
import           Network.HTTP.Client.Internal             (getRedirectedRequest, insertCookiesIntoRequest,
                                                          makeConnection, requestBuilder)

redirectPolicyChecks :: IO [(Text, Bool)]
redirectPolicyChecks = do
  now <- getCurrentTime
  let jar = createCookieJar
        [ Cookie
            { cookie_name = "sample"
            , cookie_value = "value"
            , cookie_expiry_time = addUTCTime 3600 now
            , cookie_domain = "example.test"
            , cookie_path = "/"
            , cookie_creation_time = now
            , cookie_last_access_time = now
            , cookie_persistent = False
            , cookie_host_only = True
            , cookie_secure_only = False
            , cookie_http_only = False
            }
        ]
      traceHeader = ("X-Trace", "trace")
      hostPolicyHeader = ("X-Host-Policy", "policy")
      authHeader = ("Authorization", "Bearer sample")
      proxyAuthHeader = ("Proxy-Authorization", "Basic sample")
      cookieHeader = ("Cookie", "sample=value")
      initial = defaultRequest
        { host = "example.test"
        , cookieJar = Just jar
        , requestHeaders = [authHeader, proxyAuthHeader, traceHeader, hostPolicyHeader]
        , shouldStripHeaderOnRedirect = (`elem` [fst authHeader, fst hostPolicyHeader])
        , shouldStripHeaderOnRedirectIfOnDifferentHostOnly = True
        }
      withCookies req = fst (insertCookiesIntoRequest req jar now)
      follow original current location =
        case getRedirectedRequest original (withCookies current) [("Location", location)] jar 302 of
          Just req -> prepareRedirectForFetch req
          Nothing -> fail "Expected a redirected request"
      forwarded req = do
        written <- newIORef mempty
        connection <- makeConnection (pure mempty) (\chunk -> modifyIORef' written (<> chunk)) (pure ())
        _ <- requestBuilder (withCookies req) connection
        wire <- readIORef written >>= either fail pure . parseRequest
        pure (filter ((`notElem` ["Host", "Accept-Encoding"]) . fst) (stripRedirectWireHeaders (wrHeaders wire)))
  original <- prepareRedirectForFetch initial
  same <- follow original original "/same"
  cross <- follow original same "http://example.test:8080/cross"
  later <- follow original cross "/later"
  returned <- follow original later "http://example.test/back"
  anotherHost <- follow original original "http://other.example.test/next"
  sameHeaders <- forwarded same
  crossHeaders <- forwarded cross
  laterHeaders <- forwarded later
  returnedHeaders <- forwarded returned
  anotherHostHeaders <- forwarded anotherHost
  let hasExactly expected actual = all (`elem` actual) expected && length actual == length expected
      allowed = [traceHeader, hostPolicyHeader]
  pure
    [ ("same-origin headers", hasExactly ([authHeader, proxyAuthHeader, cookieHeader] <> allowed) sameHeaders)
    , ("port-only redirect headers", hasExactly allowed crossHeaders)
    , ("later redirect headers with host-only stripping", hasExactly allowed laterHeaders)
    , ("return to the original origin", hasExactly allowed returnedHeaders)
    , ("caller policy on a different host", hasExactly [traceHeader] anotherHostHeaders)
    ]
