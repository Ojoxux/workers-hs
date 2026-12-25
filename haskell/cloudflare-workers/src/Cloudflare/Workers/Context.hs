{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | The per-request @ExecutionContext@.
module Cloudflare.Workers.Context
  ( Context
  , waitUntil
  , onAbort
  , aborted
  ) where

import           Control.Exception               (SomeException, catch,
                                                  displayException)
import qualified Data.Text                       as T

import           Cloudflare.Workers.Internal     (Context (..))
import           Cloudflare.Workers.Internal.FFI

-- | Keep the isolate alive until this action finishes, even after the
-- response has been returned. The action runs on its own Haskell thread.
-- An exception in it is written to @console.error@ and otherwise ignored,
-- so background work such as logging never fails the request.
waitUntil :: Context -> IO () -> IO ()
waitUntil (Context ctx _) act = do
  callback <- js_asyncCallback (act `catch` report)
  awaitJS (js_waitUntil ctx callback)
  where
    report (err :: SomeException) =
      consoleError ("waitUntil: " <> T.pack (displayException err))

-- | Run this action when the client disconnects, on its own Haskell thread.
-- If the client has already disconnected, it runs at once. The action is
-- registered with @ctx.waitUntil@, so its asynchronous work is not cut off
-- when the request ends. An exception in it is written to @console.error@ and
-- otherwise ignored.
--
-- The runtime delivers the event through the incoming request's
-- @AbortSignal@, on by default from compatibility date @2026-11-17@; on an
-- earlier date the signal exists but never aborts, so the action never runs.
-- See docs/abort.md.
onAbort :: Context -> IO () -> IO ()
onAbort (Context ctx req) act = do
  callback <- js_asyncCallback (act `catch` report)
  awaitJS (js_onAbort ctx req callback)
  where
    report (err :: SomeException) =
      consoleError ("onAbort: " <> T.pack (displayException err))

-- | Whether the client has disconnected.
aborted :: Context -> IO Bool
aborted (Context _ req) = awaitJS (js_aborted req)

-- | A JS function that runs the action and returns a Promise of its result.
foreign import javascript "wrapper"
  js_asyncCallback :: IO () -> IO JSVal

-- | safe: waitUntil throws if called after the request has finished. The
-- promise is registered with @ctx.waitUntil@ before the action is started:
-- if the registration throws, @go@ is never called and the action never
-- runs.
foreign import javascript safe "let go; const p = new Promise(r => { go = r; }).then(() => $2()); $1.waitUntil(p); go();"
  js_waitUntil :: JSVal -> JSVal -> IO ()

-- | Before compatibility date 2026-11-17 the signal exists but never aborts.
-- The action is started once and handed to @ctx.waitUntil@ so the runtime
-- keeps the invocation alive for it; if @waitUntil@ refuses (the request has
-- already finished), the action still runs best-effort.
foreign import javascript safe "const s = $2.signal; if (s === undefined) return; const run = () => { const p = $3(); try { $1.waitUntil(p); } catch {} }; if (s.aborted) { run(); return; } s.addEventListener('abort', run, { once: true });"
  js_onAbort :: JSVal -> JSVal -> JSVal -> IO ()

foreign import javascript safe "const s = $1.signal; return s !== undefined && s.aborted;"
  js_aborted :: JSVal -> IO Bool
