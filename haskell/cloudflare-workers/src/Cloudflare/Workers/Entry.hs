{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | The entry point for a Worker.
--
-- worker/src/runtime.mjs calls, in order:
--
-- 1. @setEnv(env, exposeErrors)@, defined here, once per isolate;
-- 2. @workerMain()@, exported by the application, which calls 'runWorker' or
--    'runWorkerWith';
-- 3. @handleRequest(request, ctx)@ for every fetch event,
--    @handleScheduled(controller, ctx)@ for every cron event and
--    @handleQueue(batch, ctx)@ for every queue batch.
--
-- An application therefore contains one wasm-specific line:
--
-- @
-- foreign export javascript "workerMain" main :: IO ()
-- @
module Cloudflare.Workers.Entry
  ( Handler
  , ScheduledHandler
  , QueueHandler
  , Handlers (..)
  , runWorker
  , runWorkerWith
  , runScheduled
  , runQueue
  ) where

import           Control.Exception                 (SomeException,
                                                    displayException, throwIO,
                                                    try)
import           Data.IORef                        (IORef, newIORef, readIORef,
                                                    writeIORef)
import qualified Data.Text                         as T
import           Network.HTTP.Types                (hContentType)
import           System.IO.Unsafe                  (unsafePerformIO)

import           Cloudflare.Workers.Fetch.Internal
import           Cloudflare.Workers.Internal       (Context (..), Env (..))
import           Cloudflare.Workers.Internal.FFI
import qualified Cloudflare.Workers.Queue          as Queue
import qualified Cloudflare.Workers.Scheduled      as Scheduled

type Handler = Request -> Context -> IO Response

type ScheduledHandler = Scheduled.Handler

type QueueHandler = Queue.Handler

-- | The handlers a Worker registers: any of fetch, scheduled and queue.
data Handlers = Handlers
  { fetchHandler     :: Maybe Handler
  , scheduledHandler :: Maybe ScheduledHandler
  , queueHandler     :: Maybe QueueHandler
  }

envRef :: IORef (Maybe Env)
envRef = unsafePerformIO (newIORef Nothing)
{-# NOINLINE envRef #-}

handlersRef :: IORef (Maybe Handlers)
handlersRef = unsafePerformIO (newIORef Nothing)
{-# NOINLINE handlersRef #-}

-- | Whether a 500 may carry exception details. Off unless makeWorker was
-- given @exposeErrors: true@.
exposeErrorsRef :: IORef Bool
exposeErrorsRef = unsafePerformIO (newIORef False)
{-# NOINLINE exposeErrorsRef #-}

foreign export javascript "setEnv"
  setEnv :: JSVal -> Bool -> IO ()

setEnv :: JSVal -> Bool -> IO ()
setEnv env exposeErrors = do
  writeIORef exposeErrorsRef exposeErrors
  writeIORef envRef (Just (Env env))

-- | Build the fetch handler from the env, once, and serve every later
-- request with it. Returns immediately: the runtime drives the requests.
runWorker :: (Env -> IO Handler) -> IO ()
runWorker mk = runWorkerWith $ \env -> do
  h <- mk env
  pure Handlers {fetchHandler = Just h, scheduledHandler = Nothing, queueHandler = Nothing}

-- | Build the handlers from the env, once, and serve every later fetch,
-- scheduled and queue event with them. A handler left as 'Nothing' fails the
-- event with a message saying none was registered.
runWorkerWith :: (Env -> IO Handlers) -> IO ()
runWorkerWith mk = do
  env <-
    readIORef envRef
      >>= maybe
        ( fail $
            "cloudflare-workers: setEnv was not called before workerMain - "
              <> "start the worker with makeWorker from runtime.mjs"
        )
        pure
  handlers <- mk env
  writeIORef handlersRef (Just handlers)

-- | A Worker with only a scheduled handler.
runScheduled :: (Env -> IO ScheduledHandler) -> IO ()
runScheduled mk = runWorkerWith $ \env -> do
  h <- mk env
  pure Handlers {fetchHandler = Nothing, scheduledHandler = Just h, queueHandler = Nothing}

-- | A Worker with only a queue consumer handler.
runQueue :: (Env -> IO QueueHandler) -> IO ()
runQueue mk = runWorkerWith $ \env -> do
  h <- mk env
  pure Handlers {fetchHandler = Nothing, scheduledHandler = Nothing, queueHandler = Just h}

-- | JSFFI exports are asynchronous: JavaScript sees @Promise<Response>@.
foreign export javascript "handleRequest"
  handleRequest :: JSVal -> JSVal -> IO JSVal

handleRequest :: JSVal -> JSVal -> IO JSVal
handleRequest jsReq jsCtx = do
  -- First, so that a failure anywhere below can still be reported under it.
  ray <- textFromJS <$> js_rayId jsReq
  result <- try $ do
    handlers <- readHandlers
    handler <-
      maybe
        (fail "cloudflare-workers: no fetch handler registered - did workerMain register one?")
        pure
        (fetchHandler handlers)
    req <- fromJSRequest jsReq
    res <- handler req (Context jsCtx jsReq)
    toJSResponse res
  case result of
    Right jsRes -> pure jsRes
    Left (err :: SomeException) -> do
      let detail = "cloudflare-workers: unhandled exception\n" <> T.pack (displayException err)
          rayLine = "ray: " <> ray <> "\n"
      consoleError (detail <> "\n" <> rayLine)
      exposeErrors <- readIORef exposeErrorsRef
      let body
            | exposeErrors = detail <> "\n" <> rayLine
            | otherwise = "Internal Server Error\n" <> rayLine
      toJSResponse (response 500 [(hContentType, "text/plain; charset=utf-8")] (bodyText body))

-- | JSFFI exports are asynchronous: JavaScript sees @Promise<void>@. A
-- failure is logged and rethrown, so the runtime reports the invocation as
-- failed (and retries it, unless the handler called 'Scheduled.noRetry').
foreign export javascript "handleScheduled"
  handleScheduled :: JSVal -> JSVal -> IO ()

handleScheduled :: JSVal -> JSVal -> IO ()
handleScheduled jsController jsCtx = do
  result <- try $ do
    handlers <- readHandlers
    handler <-
      maybe
        (fail "cloudflare-workers: no scheduled handler registered - did workerMain register one?")
        pure
        (scheduledHandler handlers)
    -- A scheduled event has no request: pass the context in its place so the
    -- abort accessors see no signal.
    handler (Scheduled.Scheduled jsController) (Context jsCtx jsCtx)
  case result of
    Right () -> pure ()
    Left (err :: SomeException) -> do
      consoleError
        ( "cloudflare-workers: unhandled exception in scheduled event\n"
            <> T.pack (displayException err)
        )
      throwIO err

-- | JSFFI exports are asynchronous: JavaScript sees @Promise<void>@. A
-- failure is logged and rethrown, so Cloudflare retries the batch unless the
-- handler acked or retried it.
foreign export javascript "handleQueue"
  handleQueue :: JSVal -> JSVal -> IO ()

handleQueue :: JSVal -> JSVal -> IO ()
handleQueue jsBatch jsCtx = do
  result <- try $ do
    handlers <- readHandlers
    handler <-
      maybe
        (fail "cloudflare-workers: no queue handler registered - did workerMain register one?")
        pure
        (queueHandler handlers)
    handler (Queue.Batch jsBatch) (Context jsCtx jsCtx)
  case result of
    Right () -> pure ()
    Left (err :: SomeException) -> do
      consoleError
        ( "cloudflare-workers: unhandled exception in queue event\n"
            <> T.pack (displayException err)
        )
      throwIO err

readHandlers :: IO Handlers
readHandlers =
  readIORef handlersRef
    >>= maybe
      ( fail $
          "cloudflare-workers: no handler registered - "
            <> "did workerMain call runWorker?"
      )
      pure

-- | The request's @cf-ray@ header, or a fresh UUID when it has none, to tie
-- a 500 body to its @console.error@ line. Wrapped so that it cannot throw.
foreign import javascript unsafe "(() => { try { const r = $1.headers.get('cf-ray'); if (r) return r; } catch {} return crypto.randomUUID(); })()"
  js_rayId :: JSVal -> IO JSString
