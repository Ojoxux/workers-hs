{-# LANGUAGE OverloadedStrings #-}

-- | Cron Triggers: the scheduled events a Worker receives.
--
-- Register a handler with 'Cloudflare.Workers.Entry.runWorkerWith' or
-- 'Cloudflare.Workers.Entry.runScheduled'. See docs/scheduled.md.
module Cloudflare.Workers.Scheduled
  ( Scheduled (..)
  , Handler
  , cron
  , scheduledTime
  , noRetry
  ) where

import           Data.Text                       (Text)
import qualified Data.Text                       as T
import           Data.Time.Clock.POSIX           (posixSecondsToUTCTime)
import           Data.Time.Clock                 (UTCTime)
import           Text.Read                       (readMaybe)

import           Cloudflare.Workers.Context      (Context)
import           Cloudflare.Workers.Internal.FFI

-- | The event a scheduled handler receives: the cron trigger that fired and
-- when.
newtype Scheduled = Scheduled JSVal

-- | What a scheduled handler runs: the event and the per-event 'Context'
-- (@waitUntil@ works; there is no client, so 'aborted' is always 'False').
type Handler = Scheduled -> Context -> IO ()

-- | The cron expression that fired this event.
cron :: Scheduled -> IO Text
cron (Scheduled c) = textFromJS <$> js_cron c

-- | When the event was scheduled to fire, in UTC.
scheduledTime :: Scheduled -> IO UTCTime
scheduledTime (Scheduled c) = do
  ms <- textFromJS <$> js_scheduledTime c
  case readMaybe (T.unpack ms) :: Maybe Integer of
    Just n  -> pure (posixSecondsToUTCTime (fromIntegral n / 1000))
    Nothing -> fail ("scheduled: bad scheduledTime " <> T.unpack ms)

-- | Tell the runtime not to retry this event if the handler fails. Without
-- it, a failed scheduled invocation is retried.
noRetry :: Scheduled -> IO ()
noRetry (Scheduled c) = js_noRetry c

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

foreign import javascript unsafe "$1.cron"
  js_cron :: JSVal -> IO JSString

foreign import javascript unsafe "String($1.scheduledTime)"
  js_scheduledTime :: JSVal -> IO JSString

foreign import javascript unsafe "if (typeof $1.noRetry === 'function') $1.noRetry();"
  js_noRetry :: JSVal -> IO ()
