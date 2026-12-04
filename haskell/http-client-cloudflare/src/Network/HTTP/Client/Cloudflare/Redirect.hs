{-# LANGUAGE OverloadedStrings #-}

-- | Credential handling for redirects followed by the Fetch manager.
module Network.HTTP.Client.Cloudflare.Redirect
  ( stripCredentialsOnCrossOriginRedirect
  , credentialHeaders
  , prepareRedirectForFetch
  , stripRedirectWireHeaders
  ) where

import qualified Data.ByteString.Char8 as BC
import qualified Data.CaseInsensitive  as CI
import           Network.HTTP.Client   (Request, host, port, requestHeaders,
                                        secure, shouldStripHeaderOnRedirect)
import           Network.HTTP.Types    (HeaderName, RequestHeaders)

-- | Headers suppressed for the rest of the redirect chain after an origin change.
credentialHeaders :: [HeaderName]
credentialHeaders = ["Authorization", "Proxy-Authorization", "Cookie"]

-- | A 'Network.HTTP.Client.managerModifyRequest' that removes existing
-- 'credentialHeaders' on every hop after an origin change (scheme, host,
-- port), even when http-client restores headers or the chain returns to the
-- first origin. The caller's header-stripping predicate still applies.
--
-- http-client gives this hook no way to tell a redirect from a first
-- request, so each hop's origin and suppression state are recorded in its
-- 'shouldStripHeaderOnRedirect': a redirected request is built from the
-- request sent before it and inherits that field. The recorded answers are
-- given only for names that cannot be real header names (they contain a
-- newline); every other name is passed to the predicate that was there
-- before. As a result, a request taken from a response or exception and
-- sent again to a different origin also loses these headers.
stripCredentialsOnCrossOriginRedirect :: Request -> IO Request
stripCredentialsOnCrossOriginRedirect req =
  pure req
    { requestHeaders = if suppress then filter (not . isCredential . fst) (requestHeaders req) else requestHeaders req
    , shouldStripHeaderOnRedirect = \name ->
        if isMarker name
          then name == markerYes || name == origin || (name == markerSuppressed && suppress)
          else previous name
    }
  where
    previous = shouldStripHeaderOnRedirect req
    origin = originName req
    -- A predicate that was never recorded answers both alike.
    recorded = previous markerYes && not (previous markerNo)
    suppress = recorded && (previous markerSuppressed || not (previous origin))

-- | Pass the suppression state to the Fetch bridge. http-client may insert
-- a jar cookie after the request hook runs, so the bridge needs to check the
-- serialized headers. The reserved header is removed before calling fetch.
prepareRedirectForFetch :: Request -> IO Request
prepareRedirectForFetch req = do
  prepared <- stripCredentialsOnCrossOriginRedirect req
  let marker = [(suppressionHeader, "") | shouldStripHeaderOnRedirect prepared markerSuppressed]
  pure prepared {requestHeaders = marker <> filter ((/= suppressionHeader) . fst) (requestHeaders prepared)}

-- | Consume the bridge's suppression marker and remove any credentials
-- that were added after the request hook.
stripRedirectWireHeaders :: RequestHeaders -> RequestHeaders
stripRedirectWireHeaders headers
  | any ((== suppressionHeader) . fst) headers =
      filter (\(name, _) -> name /= suppressionHeader && not (isCredential name)) headers
  | otherwise = headers

isCredential :: HeaderName -> Bool
isCredential = (`elem` credentialHeaders)

suppressionHeader :: HeaderName
suppressionHeader = "X-Workers-HS-Suppress-Redirect-Credentials"

markerPrefix :: BC.ByteString
markerPrefix = "\nhttp-client-cloudflare "

markerYes, markerNo, markerSuppressed :: HeaderName
markerYes = CI.mk (markerPrefix <> "recorded")
markerNo = CI.mk (markerPrefix <> "unrecorded")
markerSuppressed = CI.mk (markerPrefix <> "suppressed")

isMarker :: HeaderName -> Bool
isMarker = BC.isPrefixOf markerPrefix . CI.original

originName :: Request -> HeaderName
originName r =
  CI.mk
    ( markerPrefix <> "origin "
        <> (if secure r then "https" else "http")
        <> "://" <> CI.foldedCase (CI.mk (host r))
        <> ":" <> BC.pack (show (port r))
    )
