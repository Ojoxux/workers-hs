# Supported WAI features

Everything below is verified end to end, by `scripts/test.sh` and by `curl`
against `wrangler dev`.

It implements the parts of WAI that Workers can support. Where a faithful
implementation is not possible, the handler fails loudly rather than
pretending.

## Request

| Field | Notes |
|---|---|
| `requestMethod` | |
| `rawPathInfo`, `pathInfo` | from `new URL(request.url).pathname` |
| `rawQueryString`, `queryString` | from `.search` (a bare `?` is kept) |
| `requestHeaders` | names arrive lowercased, as the Fetch API normalizes them; repeated headers arrive joined with `, `; `Cookie` is passed as is (see below) |
| `requestBody` | read as it arrives, chunk by chunk; see [streaming.md](streaming.md) |
| `requestBodyLength` | `KnownLength` from `Content-Length` (digits only; anything else counts as absent), not checked against the body (see below); `ChunkedBody` for a body without one; `KnownLength 0` without a body |
| `isSecure` | `protocol === 'https:'`; `X-Forwarded-Proto` and friends are dropped so wai-extra's `appearsSecure` cannot be flipped by a client |
| `remoteHost` | recovered from `CF-Connecting-IP`, IPv4 or IPv6; set by the caller outside the internet edge (see below) |
| `httpVersion` | always `HTTP/1.1` — Workers does not expose the real version |
| `vault` | holds the request's `Context`; read it with `requestContext` |
| `requestHeaderHost` | the `Host` header, as WAI documents the field. workerd builds `request.url` from that same header, so the URL's authority is no more trustworthy; set a fixed `approot` (see [yesod.md](yesod.md)) to stop a client choosing the host in generated links |

`remoteHost` has to be a `SockAddr`, which Workers has no direct equivalent for:
an IPv4 address becomes `SockAddrInet`, an IPv6 one `SockAddrInet6`, and a
missing or unparsable header the `0.0.0.0:0` placeholder. The port is always 0.

`CF-Connecting-IP` is only trustworthy for requests that come through the
internet edge. Under `wrangler dev` a value the client sends passes through, a
service-binding caller can set any value or none (giving the placeholder), and
Cloudflare documents that subrequests from a Worker in the same zone reflect
`x-real-ip`, which that Worker can set. Do not use `remoteHost` for
authorization unless the Worker is reachable only from the internet edge.

The `Cookie` header is passed as is. A browser sends one `Cookie` line joined
with `; `, but a cookie set as `lang=x, _SESSION=…` reaches the Worker as
`lang=x, _SESSION=…`, and splitting it at `, ` would let one cookie inject
another (a session cookie, or a `__Host-` one set from a sibling subdomain).
The runtime joins repeated `Cookie` lines with `, ` too, so a non-browser
client that sends several of them gets one cookie, whose value runs on into
the next, from WAI cookie parsers.

`requestBodyLength` is the `Content-Length` the request declares. A
service-binding caller can send one that does not match the body, so do not
rely on it to limit the body size; count the bytes read instead. Yesod's
`maximumContentLength` counts them, so it is not affected.

`rawPathInfo` and `rawQueryString` come from the request URL with its fragment,
if any, dropped first — `#frag` is never sent to a server, but `request.url` can
carry one for service-binding, self-fetch and test requests.

## Response

| Constructor | Notes |
|---|---|
| `responseLBS`, `responseBuilder` (`ResponseBuilder`) | fully supported |
| `responseStream` (`ResponseStream`) | streamed: sent in chunks of about 16 KB, or at each `flush`; `respond` returns once the body is written. See [streaming.md](streaming.md) |

Status codes and response headers pass through. `101`, `204`, `205` and `304` get
a `null` body, because `new Response(body, ...)` rejects a body for those; a
`responseStream` with `204`, `205` or `304` does not run its writer. A
header name or value containing NUL is rejected with a `500` rather than being
split into extra headers.

Uncaught exceptions in the `Application` become a generic `500`; the exception
text goes to `console.error`, not to the client. See
[Error responses](architecture.md#error-responses).

## Env and ExecutionContext

`runCloudflareWith` passes the Worker's env to the code that builds the
`Application`, once per isolate:

```haskell
main = runCloudflareWith $ \env -> do
  key <- Env.var env "SESSION_KEY"
  toWaiAppPlain (App key)
```

String entries — Secrets as well as `vars` — are also copied into the process
environment unless `envAsEnviron: false` is passed to `makeWorker`, so
`lookupEnv` works. Inside a handler, `requestContext req` returns the
`Context` for `waitUntil`.

## Not supported

| Feature | Behaviour |
|---|---|
| `responseFile` | `501`, with an explanatory body — there is no filesystem. Serve static files with Workers Static Assets; for yesod-static see [yesod.md](yesod.md#static-files) |
| `responseRaw` | `501` — requires hijacking the connection |
| WebSocket | supported through `runCloudflareWithWebSockets`, not `responseRaw`: an upgrade request goes to a `WebSocketApp` with a Workers `WebSocket`; see [websocket.md](websocket.md) |
| Trailers, HTTP/2 details, `Expect: 100-continue` | not represented |
| `HEAD` | not special-cased; the runtime drops the body |
| Yesod file uploads, gzip middleware | link, but rest on shimmed code paths; untested |
| Persistent on PostgreSQL or MySQL | not covered; would need Workers' TCP `connect()` (or Hyperdrive). Persistent on D1 is supported; see [persistent-d1.md](persistent-d1.md) and [d1.md](d1.md) |
| Durable Objects | not covered yet. Queues (a producer binding and a queue handler) and Cron Triggers (a scheduled handler) are supported next to the application; see [queues.md](queues.md) and [scheduled.md](scheduled.md) |

## How streaming works

The `Application` runs on its own Haskell thread. For `responseStream`, the
handler returns a `Response` whose body is the readable side of a
`TransformStream` as soon as `respond` is called, and the `StreamingBody` writes
into it on another thread; `respond` returns once the body is written, so the
application's finalizers run after it. The request is kept alive with
`waitUntil` until that thread, finalizers included, has finished.
`requestBody` awaits one chunk of the JavaScript request stream per call. Both
rest on `bodyStream` and `bodyReader` in `Cloudflare.Workers.Fetch`; see
[streaming.md](streaming.md).
