{-# LANGUAGE OverloadedStrings #-}
module RedirectPolicy (runRedirectChecks) where

import Control.Monad (forM_)
import qualified Data.ByteString.Lazy as L
import Data.Time.Clock (addUTCTime, getCurrentTime)
import Network.HTTP.Client
import Network.HTTP.Client.Cloudflare (newFetchManager)

-- The Node fixture records what the Fetch bridge sends. Exercise both public
-- redirect entry points, including an independent send of a returned Request.
runRedirectChecks :: IO ()
runRedirectChecks = do
  manager <- newFetchManager
  now <- getCurrentTime
  let cookie domain value = Cookie
        { cookie_name = "view", cookie_value = value, cookie_domain = domain, cookie_path = "/"
        , cookie_expiry_time = addUTCTime 3600 now, cookie_creation_time = now, cookie_last_access_time = now
        , cookie_persistent = True, cookie_host_only = True, cookie_secure_only = False, cookie_http_only = False
        }
      jar = createCookieJar [cookie "a.example.test" "source", cookie "b.example.test" "destination"]
      initial = (parseRequest_ "http://a.example.test/start")
        { cookieJar = Just jar
        , requestHeaders = [("Authorization", "sample"), ("Proxy-Authorization", "sample"), ("X-Trace", "keep")]
        , shouldStripHeaderOnRedirect = (== "Authorization")
        , shouldStripHeaderOnRedirectIfOnDifferentHostOnly = True
        }
      withHistory req = withResponseHistory req manager $ \history -> do
        let res = hrFinalResponse history
        body <- L.fromChunks <$> brConsume (responseBody res)
        pure res { responseBody = body }
  forM_ [flip httpLbs manager, withHistory] $ \send -> do
    -- A -> B -> B -> A exercises jar selection, intermediate Set-Cookie,
    -- and upstream's restoration of original headers on the return to A.
    res <- send initial
    let returned = getOriginalRequest res
    _ <- send returned { path = "/reuse", requestHeaders = [("Cookie", "view=fresh"), ("Authorization", "fresh")], cookieJar = Nothing }
    _ <- send initial { path = "/explicit", cookieJar = Nothing, requestHeaders = [("Cookie", "view=explicit")] }
    let scoped = (cookie "a.example.test" "private") { cookie_path = "/private" }
    _ <- send initial { path = "/private", cookieJar = Just (createCookieJar [scoped]), requestHeaders = [] }
    pure ()
