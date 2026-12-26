{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Workers WebSockets: accept an upgrade request and exchange messages over
-- the connection.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.WebSocket as WebSocket
--
-- ws <- WebSocket.accept
-- res <- WebSocket.upgrade ws
-- -- send @res@ from a fetch handler; then
-- msg <- WebSocket.receive ws
-- @
--
-- The Workers runtime does the HTTP upgrade and WebSocket framing; this
-- binding works on whole messages. See docs/websocket.md.
module Cloudflare.Workers.WebSocket
  ( WebSocket
  , Message (..)
  , accept
  , upgrade
  , upgradeWith
  , receive
  , sendText
  , sendBytes
  , close
  , WebSocketException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import qualified Data.ByteString                 as B
import           Data.Text                       (Text)
import qualified Data.Text                       as T

import qualified Cloudflare.Workers.Fetch.Internal as FI
import           Cloudflare.Workers.Internal.FFI

-- | The server side of a WebSocket pair. Create it with 'accept' and hand
-- 'upgrade' back from a fetch handler.
newtype WebSocket = WebSocket JSVal

-- | A received message.
data Message
  = TextMessage Text
  | BinaryMessage B.ByteString
  deriving (Eq, Show)

-- | The runtime refused a WebSocket call: a send after the connection closed,
-- an invalid close code, an upgrade that cannot be built. The message is the
-- runtime's.
newtype WebSocketException = WebSocketException {webSocketMessage :: Text}
  deriving (Show)

instance Exception WebSocketException where
  displayException e = "websocket: " <> T.unpack (webSocketMessage e)

wsCall :: IO a -> IO a
wsCall act =
  try (awaitJS act) >>= either (throwIO . WebSocketException . jsErrorMessage) pure

-- | Create a WebSocket pair and accept the server side.
accept :: IO WebSocket
accept = WebSocket <$> wsCall js_accept

-- | The @101@ response that upgrades the incoming request. Return it from the
-- fetch handler that called 'accept'; afterwards use the 'WebSocket' to
-- receive and send messages.
upgrade :: WebSocket -> IO FI.Response
upgrade (WebSocket st) = wsCall (js_upgrade st) >>= FI.fromJSResponse

-- | 'upgrade' selecting a subprotocol: send a @Sec-WebSocket-Protocol@ header
-- with the one the client offered in @Sec-WebSocket-Protocol@.
upgradeWith :: WebSocket -> Text -> IO FI.Response
upgradeWith (WebSocket st) proto =
  wsCall (js_upgradeWith st (textToJS proto)) >>= FI.fromJSResponse

-- | Wait for the next message; 'Nothing' once the connection has closed.
receive :: WebSocket -> IO (Maybe Message)
receive (WebSocket st) = do
  v <- wsCall (js_receive st)
  absent <- js_isNull v
  if absent
    then pure Nothing
    else do
      tag <- js_indexNumber v 0
      case tag of
        1 -> Just . TextMessage . textFromJS <$> js_indexString v 1
        2 -> Just . BinaryMessage <$> (js_index v 1 >>= fromJSBytes)
        t -> throwIO (WebSocketException ("unexpected message tag " <> T.pack (show t)))

-- | Send a text message.
sendText :: WebSocket -> Text -> IO ()
sendText (WebSocket st) t = wsCall (js_sendText st (textToJS t))

-- | Send a binary message.
sendBytes :: WebSocket -> B.ByteString -> IO ()
sendBytes (WebSocket st) b = toJSBytes b >>= wsCall . js_sendBytes st

-- | Close the connection with a code (1000 is a normal close) and a reason of
-- at most 123 bytes.
close :: WebSocket -> Int -> Text -> IO ()
close (WebSocket st) code reason = wsCall (js_close st code (textToJS reason))

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | One JS-side state object per connection: the server socket, the client
-- socket for the upgrade response, and a queue of messages that arrived before
-- anyone called 'receive'.
foreign import javascript safe "const pair = new WebSocketPair(); const client = pair[0]; const server = pair[1]; server.accept(); const MAX_QUEUE = 1024; const MAX_BYTES = 8 * 1024 * 1024; const encoder = new TextEncoder(); const state = { ws: server, client, queue: [], waiting: [], closed: false, queuedBytes: 0 }; const finish = () => { if (state.closed) return; state.closed = true; while (state.waiting.length > 0) state.waiting.shift()(null); }; const deliver = (msg) => { if (state.closed) return; if (state.waiting.length > 0) { state.waiting.shift()(msg); } else if (state.queue.length > 0 && (state.queue.length >= MAX_QUEUE || state.queuedBytes + msg[2] > MAX_BYTES)) { try { server.close(1009, 'message queue overflow'); } catch {} finish(); } else { state.queue.push(msg); state.queuedBytes += msg[2]; } }; let chain = Promise.resolve(); server.addEventListener('message', (e) => { chain = chain.then(async () => { if (typeof e.data === 'string') { deliver([1, e.data, encoder.encode(e.data).length]); } else { const buf = e.data instanceof ArrayBuffer ? e.data : await e.data.arrayBuffer(); const bytes = new Uint8Array(buf); deliver([2, bytes, bytes.byteLength]); } }).catch(() => {}); }); server.addEventListener('close', finish); server.addEventListener('error', finish); return state;"
  js_accept :: IO JSVal

foreign import javascript safe "return new Response(null, { status: 101, webSocket: $1.client });"
  js_upgrade :: JSVal -> IO JSVal

foreign import javascript safe "return new Response(null, { status: 101, webSocket: $1.client, headers: { 'Sec-WebSocket-Protocol': $2 } });"
  js_upgradeWith :: JSVal -> JSString -> IO JSVal

foreign import javascript safe "return new Promise((resolve) => { const st = $1; if (st.queue.length > 0) { const m = st.queue.shift(); st.queuedBytes -= m[2]; resolve(m); } else if (st.closed) resolve(null); else st.waiting.push(resolve); });"
  js_receive :: JSVal -> IO JSVal

foreign import javascript safe "$1.ws.send($2);"
  js_sendText :: JSVal -> JSString -> IO ()

foreign import javascript safe "$1.ws.send($2);"
  js_sendBytes :: JSVal -> JSVal -> IO ()

foreign import javascript safe "$1.ws.close($2, $3);"
  js_close :: JSVal -> Int -> JSString -> IO ()

foreign import javascript unsafe "$1 === null || $1 === undefined"
  js_isNull :: JSVal -> IO Bool

foreign import javascript unsafe "Number($1[$2])"
  js_indexNumber :: JSVal -> Int -> IO Double

foreign import javascript unsafe "$1[$2]"
  js_index :: JSVal -> Int -> IO JSVal

foreign import javascript unsafe "String($1[$2])"
  js_indexString :: JSVal -> Int -> IO JSString
