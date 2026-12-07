{-# LANGUAGE OverloadedStrings #-}

module Network.HTTP.Client.Cloudflare.Redirect (stripRedirectCredential) where

import qualified Data.CaseInsensitive as CI
import Network.HTTP.Client (RedirectContext, host, port, redirectNextRequest,
                            redirectPreviousRequests, secure)
import Network.HTTP.Types (HeaderName)

-- | Once the chain crosses an origin, suppress inherited credential headers
-- on subsequent hops, even if another redirect restores the original host.
stripRedirectCredential :: RedirectContext -> HeaderName -> Bool
stripRedirectCredential context =
  let destination = origin (redirectNextRequest context)
      crossed = any ((/= destination) . origin) (redirectPreviousRequests context)
  in \name -> crossed && name `elem` ["Authorization", "Proxy-Authorization", "Cookie"]
  where
    origin req = (secure req, CI.mk (host req), port req)
