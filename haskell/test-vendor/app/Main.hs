{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE ViewPatterns #-}

-- | Checks the packages vendored under haskell/vendor against published
-- known-answer vectors. Driven by test/vendor.test.mjs; not an example to
-- copy.
module Main (main) where

import qualified Codec.CBOR.Decoding            as D
import qualified Codec.CBOR.Encoding            as E
import           Codec.CBOR.Read                (deserialiseFromBytes)
import           Codec.CBOR.Write               (toStrictByteString)
import           Control.Exception              (try)
import           Crypto.Cipher.AES              (AES128)
import           Crypto.Cipher.Types            (cipherInit, ecbEncrypt)
import           Crypto.Error                   (throwCryptoError)
import           Crypto.Hash                    (SHA256 (..), hashWith)
import           Crypto.MAC.HMAC                (HMAC, hmac)
import qualified Crypto.PubKey.Curve25519       as X25519
import qualified Crypto.PubKey.Curve448         as X448
import           Crypto.Random                  (getRandomBytes)
import qualified Data.ByteArray                 as BA
import qualified Data.ByteArray.Encoding        as BAE
import qualified Data.ByteString                as B
import qualified Data.ByteString.Char8          as BC
import qualified Data.ByteString.Lazy           as BL
import qualified Data.CaseInsensitive           as CI
import           Data.IORef                     (atomicModifyIORef', newIORef)
import           Data.Int                       (Int64)
import           Data.Maybe                     (fromMaybe)
import           Data.Text                      (Text)
import qualified Data.Text                      as T
import qualified Data.Text.Encoding             as TE
import           Data.Word                      (Word64)
import           Network.HTTP.Client            (HttpException (..), Manager, Proxy (..),
                                                 RequestBody (..), applyBasicAuth, httpLbs,
                                                 managerSetProxy, method, newManager,
                                                 parseRequest, path, redirectCount, requestBody,
                                                 requestHeaders, responseBody, responseHeaders,
                                                 responseStatus, useProxy)
import           Network.HTTP.Client.Cloudflare (fetchManagerSettings, newFetchManager)
import           Network.HTTP.Types             (statusCode)
import           Network.Wai.Handler.Cloudflare (runCloudflare)
import           RedirectPolicy                 (redirectPolicyChecks)
import           Text.Read                      (readMaybe)
import qualified Web.ClientSession              as CS
import           Yesod.Auth
import           Yesod.Auth.OAuth2.GitHub       (oauth2GitHub)
import           Yesod.Core
import           Yesod.Form.I18n.English        (englishFormMessage)
import           Yesod.Form.Types               (FormMessage)

-- | The Manager sends requests through fetch (http-client-cloudflare). The auth
-- subsite only boots here; /http exercises the Manager directly.
newtype App = App Manager

mkYesod "App" [parseRoutes|
/vectors VectorsR GET
/random  RandomR  GET
/clientsession ClientSessionR GET
/http HttpR GET
/redirect-policy RedirectPolicyR GET
/auth AuthR Auth getAuth
|]

instance Yesod App where
  makeSessionBackend _ = pure Nothing

instance RenderMessage App FormMessage where
  renderMessage _ _ = englishFormMessage

instance YesodAuth App where
  type AuthId App = Text
  loginDest _ = VectorsR
  logoutDest _ = VectorsR
  authPlugins _ = [oauth2GitHub "test-client-id" "test-client-secret"]
  authenticate = pure . Authenticated . credsIdent
  maybeAuthId = lookupSession credsKey
  authHttpManager = (\(App m) -> m) <$> getYesod

-- | A named check: expected and actual, both as printable bytes.
type Check = (Text, B.ByteString, B.ByteString)

-- | "ok <count>" when every check passes, otherwise one line per failure.
getVectorsR :: Handler Text
getVectorsR = liftIO (report <$> sequence checks)

getRedirectPolicyR :: Handler Text
getRedirectPolicyR = liftIO $ do
  results <- redirectPolicyChecks
  pure (report [(name, "True", BC.pack (show passed)) | (name, passed) <- results])

checks :: [IO Check]
checks = cryptoChecks <> map pure cborChecks

report :: [Check] -> Text
report cs =
  case [ name <> ": expected " <> TE.decodeUtf8 e <> ", got " <> TE.decodeUtf8 a
       | (name, e, a) <- cs
       , e /= a
       ] of
    [] -> "ok " <> T.pack (show (length cs))
    failures -> T.intercalate "\n" failures

cryptoChecks :: [IO Check]
cryptoChecks =
  [ pure
      ( "sha256 abc"
      , "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      , hex (hashWith SHA256 ("abc" :: B.ByteString))
      )
  , pure
      ( "aes128 fips-197 c.1"
      , "69c4e0d86a7b0430d8cdb78070b4c55a"
      , hex (ecbEncrypt aes (unhex "00112233445566778899aabbccddeeff"))
      )
  , pure
      ( "hmac-sha256 rfc4231 case 1"
      , "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
      , hex (hmac (B.replicate 20 0x0b) ("Hi There" :: B.ByteString) :: HMAC SHA256)
      )
  , pure
      ( "hmac-sha256 rfc4231 case 2"
      , "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
      , hex (hmac ("Jefe" :: B.ByteString) ("what do ya want for nothing?" :: B.ByteString) :: HMAC SHA256)
      )
  , pure
      ( "x25519 rfc7748 5.2"
      , "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"
      , hex
          ( X25519.dh
              (throwCryptoError (X25519.publicKey (unhex "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c")))
              (throwCryptoError (X25519.secretKey (unhex "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4")))
          )
      )
  , pure
      ( "x448 rfc7748 6.2"
      , "07fff4181ac6cc95ec1c16a94a0f74d12da232ce40a77552281d282bb60c0b56fd2464c335543936521c24403085d59a449a5037514a879d"
      , hex
          ( X448.dh
              (throwCryptoError (X448.publicKey (unhex "3eb7a829b0cd20f5bcfc0b599b6feccf6da4627107bdb0d4f345b43027d8b972fc3e34fb4232a13ca706dcb57aec3dae07bdc1c67bf33609")))
              (throwCryptoError (X448.secretKey (unhex "9a8f4925d1519f5775cf46b04b5800d4ee9ee8bae8bc5565d498c28dd9c9baf574a9419744897391006382a6f127ab1d9ac2d8c0a598726b")))
          )
      )
  , pure
      ( "memory constEq"
      , "True False"
      , BC.pack (show (BA.constEq abc abc) <> " " <> show (BA.constEq abc ("abd" :: B.ByteString)))
      )
  , pure ("memory convert", "616263", hex (BA.convert abc :: BA.Bytes))
  , pure
      ( "memory convert round trip"
      , "True"
      , BC.pack (show (BA.convert (BA.convert abc :: BA.Bytes) == abc))
      )
  ]
  where
    aes = throwCryptoError (cipherInit (B.pack [0 .. 15])) :: AES128
    abc = "abc" :: B.ByteString

-- | RFC 8949 appendix A, plus the 32-bit boundaries the vendored cborg patch
-- touches. Each encode check compares bytes; each decode check decodes the
-- expected bytes back and compares the value.
cborChecks :: [Check]
cborChecks =
  concat
    [ word64 0 "00"
    , word64 1 "01"
    , word64 10 "0a"
    , word64 23 "17"
    , word64 24 "1818"
    , word64 25 "1819"
    , word64 100 "1864"
    , word64 255 "18ff"
    , word64 256 "190100"
    , word64 1000 "1903e8"
    , word64 65535 "19ffff"
    , word64 65536 "1a00010000"
    , word64 1000000 "1a000f4240"
    , word64 4294967295 "1affffffff"
    , word64 4294967296 "1b0000000100000000"
    , word64 1000000000000 "1b000000e8d4a51000"
    , word64 9223372036854775808 "1b8000000000000000"
    , word64 18446744073709551615 "1bffffffffffffffff"
    , int64 (-1) "20"
    , int64 (-10) "29"
    , int64 (-24) "37"
    , int64 (-25) "3818"
    , int64 (-100) "3863"
    , int64 (-1000) "3903e7"
    , int64 (-9223372036854775808) "3b7fffffffffffffff"
    , integer (-18446744073709551616) "3bffffffffffffffff"
    , [ encode "double 1.1" "fb3ff199999999999a" (E.encodeDouble 1.1)
      , encode "double 1.0e300" "fb7e37e43c8800759c" (E.encodeDouble 1.0e300)
      , encode "double -4.1" "fbc010666666666666" (E.encodeDouble (-4.1))
      , encode "float 100000.0" "fa47c35000" (E.encodeFloat 100000.0)
      , encode "bytes 01020304" "4401020304" (E.encodeBytes (B.pack [1, 2, 3, 4]))
      , encode "string IETF" "6449455446" (E.encodeString "IETF")
      , encode "array [1,2,3]" "83010203" (E.encodeListLen 3 <> E.encodeWord 1 <> E.encodeWord 2 <> E.encodeWord 3)
      , encode "map {1:2,3:4}" "a201020304" (E.encodeMapLen 2 <> E.encodeWord 1 <> E.encodeWord 2 <> E.encodeWord 3 <> E.encodeWord 4)
      , decode "double 1.1" "fb3ff199999999999a" D.decodeDouble (1.1 :: Double)
      ]
    , canonical
    ]
  where
    -- The 32-bit canonical and offset decoders never compiled before the
    -- cborg patch. A rejection is compared as "rejected" so the check does not
    -- depend on the error text.
    canonical :: [Check]
    canonical =
      [ outcome "word64 canonical rejects 1b0000000000000017" "rejected" "1b0000000000000017" D.decodeWord64Canonical
      , outcome "word64 canonical accepts 1affffffff" "4294967295" "1affffffff" D.decodeWord64Canonical
      , outcome "int64 decodes 1b7fffffffffffffff" "9223372036854775807" "1b7fffffffffffffff" D.decodeInt64
      , outcome "int64 decodes 1a80000000" "2147483648" "1a80000000" D.decodeInt64
      , outcome "int64 canonical accepts 3a7fffffff" "-2147483648" "3a7fffffff" D.decodeInt64Canonical
      , outcome "int64 canonical rejects 3a00000000" "rejected" "3a00000000" D.decodeInt64Canonical
      , outcome "peekByteOffset after one word" "1" "1718" (D.decodeWord64 *> D.peekByteOffset)
      ]

    outcome :: (Show a) => Text -> B.ByteString -> B.ByteString -> (forall s. D.Decoder s a) -> Check
    outcome name expected bytes decoder =
      ( "cbor " <> name
      , expected
      , case deserialiseFromBytes decoder (BL.fromStrict (unhex bytes)) of
          Right (_, v) -> BC.pack (show v)
          Left _ -> "rejected"
      )

    word64 :: Word64 -> B.ByteString -> [Check]
    word64 n bytes =
      let name = "word64 " <> T.pack (show n)
       in [encode name bytes (E.encodeWord64 n), decode name bytes D.decodeWord64 n]

    int64 :: Int64 -> B.ByteString -> [Check]
    int64 n bytes =
      let name = "int64 " <> T.pack (show n)
       in [encode name bytes (E.encodeInt64 n), decode name bytes D.decodeInt64 n]

    integer :: Integer -> B.ByteString -> [Check]
    integer n bytes =
      let name = "integer " <> T.pack (show n)
       in [encode name bytes (E.encodeInteger n), decode name bytes D.decodeInteger n]

    encode :: Text -> B.ByteString -> E.Encoding -> Check
    encode name expected enc = ("cbor encode " <> name, expected, hex (toStrictByteString enc))

    decode :: (Show a) => Text -> B.ByteString -> (forall s. D.Decoder s a) -> a -> Check
    decode name bytes decoder expected =
      ( "cbor decode " <> name
      , BC.pack (show expected)
      , case deserialiseFromBytes decoder (BL.fromStrict (unhex bytes)) of
          Right (rest, v) | BL.null rest -> BC.pack (show v)
          Right (rest, _) -> "trailing " <> hex (BL.toStrict rest)
          Left err -> BC.pack (show err)
      )

-- | "ok" when a value round-trips and a one-character change is rejected.
getClientSessionR :: Handler Text
getClientSessionR = liftIO $ do
  (_, key) <- CS.randomKey
  sealed <- CS.encryptIO key "payload"
  let flipAt i s = B.take i s <> BC.singleton (if BC.index s i == 'A' then 'B' else 'A') <> B.drop (i + 1) s
      tampered = flipAt (B.length sealed `div` 2) sealed
  pure $
    if CS.decrypt key sealed == Just "payload" && CS.decrypt key tampered == Nothing
      then "ok"
      else T.pack (show (CS.decrypt key sealed, CS.decrypt key tampered))

-- | Runs one http-client request through the fetch-backed Manager and
-- summarises it as: status line, selected headers, blank line, body. An
-- http-client exception becomes "exception <constructor> <details>".
--
-- Query: url (required), method, body, mode=chunked, contentType, accept,
-- basic=user:pass, redirects (redirect count), expect (Expect header value), rawPath,
-- proxy=1, bearer (Authorization: Bearer <v>), ua (User-Agent).
getHttpR :: Handler Text
getHttpR = do
  App defaultManager <- getYesod
  params <- reqGetParams <$> getRequest
  let param k = lookup k params
  -- proxy: an http-client proxy in front of the fetch Manager, which the
  -- bridge must refuse for http and https URLs alike.
  manager <- case param "proxy" of
    Just _ -> liftIO (newManager (managerSetProxy (useProxy (Proxy "127.0.0.1" 9)) fetchManagerSettings))
    Nothing -> pure defaultManager
  let bodyBytes = TE.encodeUtf8 (fromMaybe "" (param "body"))
      chunks = BC.split ',' bodyBytes
  initial <- liftIO (parseRequest (T.unpack (fromMaybe "" (param "url"))))
  streamBody <- liftIO $ do
    ref <- newIORef (zipWith (\i c -> if i == (0 :: Int) then c else "," <> c) [0 ..] chunks)
    let pop = atomicModifyIORef' ref (\xs -> case xs of [] -> ([], ""); (y : ys) -> (ys, y))
    pure (RequestBodyStreamChunked (\k -> k pop))
  let headerFor name key = maybe [] (\v -> [(CI.mk name, TE.encodeUtf8 v)]) (param key)
      withBody = case param "mode" of
        Just "chunked" -> streamBody
        _ -> RequestBodyBS bodyBytes
      req =
        maybe id (\creds -> let (u, p) = T.breakOn ":" creds in applyBasicAuth (TE.encodeUtf8 u) (TE.encodeUtf8 (T.drop 1 p))) (param "basic") $
          initial
            { method = TE.encodeUtf8 (fromMaybe "GET" (param "method"))
            , requestBody = withBody
            , requestHeaders =
                headerFor "Content-Type" "contentType"
                  <> headerFor "Accept" "accept"
                  <> headerFor "Expect" "expect"
                  <> maybe [] (\v -> [("Authorization", "Bearer " <> TE.encodeUtf8 v)]) (param "bearer")
                  <> headerFor "User-Agent" "ua"
            , redirectCount = fromMaybe 10 (readMaybe . T.unpack =<< param "redirects")
            }
      -- rawPath: set the path verbatim, bypassing parseRequest's escaping.
      req' = maybe req (\p -> req {path = TE.encodeUtf8 p}) (param "rawPath")
  result <- liftIO (try (httpLbs req' manager))
  pure $ case result of
    Left (HttpExceptionRequest _ content) -> "exception " <> T.pack (show content)
    Left other -> "exception " <> T.pack (show other)
    Right res ->
      T.intercalate "\n" $
        T.pack (show (statusCode (responseStatus res)))
          : [ TE.decodeLatin1 (CI.foldedCase k) <> ": " <> TE.decodeLatin1 v
            | (k, v) <- responseHeaders res
            , CI.foldedCase k `elem` ["content-type", "content-length", "content-encoding", "set-cookie", "location", "x-upstream"]
            ]
          <> ["", TE.decodeUtf8 (BL.toStrict (responseBody res))]

getRandomR :: Handler Text
getRandomR = liftIO (TE.decodeUtf8 . hex <$> (getRandomBytes 32 :: IO B.ByteString))

hex :: (BA.ByteArrayAccess a) => a -> B.ByteString
hex = BAE.convertToBase BAE.Base16

unhex :: B.ByteString -> B.ByteString
unhex = either error id . BAE.convertFromBase BAE.Base16

foreign export javascript "workerMain" main :: IO ()

main :: IO ()
main = do
  manager <- newFetchManager
  toWaiAppPlain (App manager) >>= runCloudflare
