# WebSockets

`Cloudflare.Workers.WebSocket` (`haskell/cloudflare-workers`) accepts a
WebSocket upgrade and exchanges whole messages over the connection. The
Workers runtime does the HTTP upgrade and the WebSocket framing; this binding
works at the message level.

## Usage from WAI or Yesod

`runCloudflareWithWebSockets` takes a `WebSocketApp` next to the application
builder. A request whose `Upgrade` header contains `websocket` goes to the
`WebSocketApp` (which receives the WAI `Request` and the accepted
`WebSocket`); every other request goes to the application as before.

```haskell
{-# LANGUAGE OverloadedStrings #-}

import qualified Cloudflare.Workers.WebSocket as WebSocket
import qualified Network.Wai                 as Wai
import           Network.Wai.Handler.Cloudflare (runCloudflareWithWebSockets)

main :: IO ()
main = runCloudflareWithWebSockets (\_ -> pure app) (\_ -> pure wsApp)
  where
    wsApp :: Wai.Request -> WebSocket.WebSocket -> IO ()
    wsApp req ws
      | Wai.pathInfo req == ["ws"] = echo ws
      | otherwise = WebSocket.close ws 1008 "not found"

    echo :: WebSocket.WebSocket -> IO ()
    echo ws = do
      message <- WebSocket.receive ws
      case message of
        Nothing -> pure ()
        Just (WebSocket.TextMessage t) -> WebSocket.sendText ws ("echo:" <> t) >> echo ws
        Just (WebSocket.BinaryMessage b) -> WebSocket.sendBytes ws b >> echo ws
```

The `WebSocketApp` runs on its own Haskell thread for as long as the connection
is open; the open connection keeps the isolate alive. When it returns, the
handler closes the connection with code 1000 (or 1011 if it threw, after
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
| `receive ws` | Waits for the next message; `Nothing` once the connection is closed. |
| `sendText ws t`, `sendBytes ws b` | Send a text or binary message. |
| `close ws code reason` | Close the connection (1000 is a normal close; the reason is at most 123 bytes). |

A failed call (sending after close, an invalid close code) throws
`WebSocketException` with the runtime's message.

## Limits

- The runtime does the upgrade and framing; this binding sees whole messages.
- A Worker can handle WebSocket connections on any route of its choice; the
  `WebSocketApp` decides which paths are accepted.

## Local development and testing

`wrangler dev` supports WebSocket connections, so `scripts/check-wrangler.mjs`
connects with Node's `WebSocket` to test-worker's `/ws` (text and binary
echo, server close code and reason) and to test-yesod's `/ws` (the WAI
wrapper), and checks that HTTP requests still reach the Yesod application.
There are no Node tests: Node has no `WebSocketPair`.
