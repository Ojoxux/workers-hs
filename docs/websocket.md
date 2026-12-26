# WebSockets

`Cloudflare.Workers.WebSocket` (`haskell/cloudflare-workers`) accepts a
WebSocket upgrade and exchanges whole messages over the connection. The
Workers runtime does the HTTP upgrade and the WebSocket framing; this binding
works at the message level.

## Usage from WAI or Yesod

`runCloudflareWithWebSockets` takes a `WebSocketApp` next to the application
builder. A request whose `Upgrade` header is `websocket` goes to the
`WebSocketApp`, which decides with a `WebSocketAction`:

- `WebSocketAccept handler` accepts the upgrade and runs `handler` on the
  connection;
- `WebSocketAcceptWith protocol handler` does the same, selecting a
  subprotocol the client offered in `Sec-WebSocket-Protocol`;
- `WebSocketRefuse response` refuses the upgrade with an ordinary WAI
  response (401, 403, ...), without creating a WebSocket.

Every other request goes to the application as before.

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.WebSocket as WebSocket
import           Network.HTTP.Types          (status403)
import qualified Network.Wai                 as Wai
import           Network.Wai.Handler.Cloudflare (WebSocketAction (..),
                                                 runCloudflareWithWebSockets)

main :: IO ()
main = runCloudflareWithWebSockets (\_ -> pure app) (\_ -> pure wsApp)
  where
    wsApp :: Wai.Request -> IO WebSocketAction
    wsApp req
      | Wai.pathInfo req == ["ws"] = pure (WebSocketAccept echo)
      | otherwise = pure (WebSocketRefuse (Wai.responseLBS status403 [] "forbidden"))

    echo :: WebSocket.WebSocket -> IO ()
    echo ws = do
      message <- WebSocket.receive ws
      case message of
        Nothing -> pure ()
        Just (WebSocket.TextMessage t) -> WebSocket.sendText ws ("echo:" <> t) >> echo ws
        Just (WebSocket.BinaryMessage b) -> WebSocket.sendBytes ws b >> echo ws
```

The handler runs on its own Haskell thread for as long as the connection is
open; the open connection keeps the isolate alive, and `waitUntil` keeps it
alive for the handler's cleanup after the client disconnects. When the handler
returns, the connection is closed with code 1000 (or 1011 if it threw, after
logging the exception to `console.error`).

## Usage without WAI

`Cloudflare.Workers.Entry` handlers can use the binding directly: `accept`
creates the pair and accepts the server side, `upgrade` returns the `101`
response to hand back from the fetch handler.

```haskell
import qualified Cloudflare.Workers.WebSocket as WebSocket

-- in a fetch handler:
ws <- WebSocket.accept
res <- WebSocket.upgrade ws
waitUntil ctx (echo ws)
pure res
```

| Function | Does |
|---|---|
| `accept` | Creates a WebSocket pair and accepts the server side. |
| `upgrade ws` | The `101` response with the client side; return it from the fetch handler. |
| `upgradeWith ws protocol` | 'upgrade' selecting a subprotocol (sent as `Sec-WebSocket-Protocol`). |
| `receive ws` | Waits for the next message; `Nothing` once the connection is closed. |
| `sendText ws t`, `sendBytes ws b` | Send a text or binary message. |
| `close ws code reason` | Close the connection (1000 is a normal close; the reason is at most 123 bytes). |

A failed call (sending after close, an invalid close code) throws
`WebSocketException` with the runtime's message.

## Limits

- The runtime does the upgrade and framing; this binding sees whole messages.
- A `WebSocket` belongs to the request that accepted it. Sending on another
  connection's socket throws (`Cannot perform I/O on behalf of a different
  request`), so broadcasting between clients needs a Durable Object or
  another shared component.
- Only an `Upgrade` header whose whole value is `websocket` goes to the
  `WebSocketApp`; values such as `h2c, websocket` are left to the
  `Application`.
- `WebSocketAcceptWith` only selects a subprotocol the client offered in
  `Sec-WebSocket-Protocol`; otherwise the upgrade is refused with a `400`.
- Messages that arrive before `receive` is called are queued up to 1024
  messages or 8 MiB (UTF-8 bytes for text); past that the connection is closed
  with code 1009. A message that arrives while the queue is empty is always
  accepted, and messages already queued are still delivered after the client
  closes.

## Local development and testing

`wrangler dev` supports WebSocket connections, so `scripts/check-wrangler.mjs`
connects with Node's `WebSocket` to test-worker's `/ws` (text and binary
echo, server close code and reason) and `/ws-proto` (subprotocol selection),
and to test-yesod's `/ws` (the WAI wrapper) and `/nope` (a refused upgrade),
and checks that HTTP requests still reach the Yesod application. There are no
Node tests: Node has no `WebSocketPair`.
