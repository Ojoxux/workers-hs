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
-- If the client has already disconnected, it runs at once. An exception in
-- it is written to @console.error@ and otherwise ignored.
--
-- The runtime delivers the event through the incoming request's
-- @AbortSignal@, on by default from compatibility date @2026-11-17@; on an
-- earlier date the action never runs. See docs/abort.md.
onAbort :: Context -> IO () -> IO ()
onAbort (Context _ req) act = do
  callback <- js_asyncCallback (act `catch` report)
  awaitJS (js_onAbort req callback)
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

-- | request.signal is absent before compatibility date 2026-11-17; then
-- nothing is registered.
foreign import javascript safe "const s = $1.signal; if (s === undefined) return; if (s.aborted) { $2(); return; } s.addEventListener('abort', () => $2(), { once: true });"
  js_onAbort :: JSVal -> JSVal -> IO ()

foreign import javascript safe "const s = $1.signal; return s !== undefined && s.aborted;"
  js_aborted :: JSVal -> IO Bool
