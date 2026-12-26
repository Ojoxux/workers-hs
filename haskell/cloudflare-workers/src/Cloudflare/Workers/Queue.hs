{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Cloudflare Queues: send messages from a Worker and consume them in a
-- queue handler.
--
-- Designed to be imported qualified:
--
-- @
-- import qualified Cloudflare.Workers.Queue as Queue
-- @
--
-- Producer: 'queue' gives the binding, 'send' and 'sendBatch' enqueue JSON
-- bodies. Consumer: register a 'Handler' with
-- 'Cloudflare.Workers.Entry.runWorkerWith' (or 'runQueue'), receive a 'Batch',
-- read its 'Message's and ack or retry them. See docs/queues.md.
module Cloudflare.Workers.Queue
  ( -- * Producer
    Queue
  , queue
  , send
  , sendWith
  , SendOptions (..)
  , defaultSendOptions
  , BatchMessage (..)
  , sendBatch
  , sendBatchWith
  , QueueMetrics (..)
  , metrics
    -- * Consumer
  , Handler
  , Batch (..)
  , Message
  , batchQueue
  , batchMessages
  , ackAll
  , retryAll
  , retryAllDelay
  , messageId
  , messageTimestamp
  , messageAttempts
  , messageBody
  , ack
  , retry
  , retryDelay
    -- * Errors
  , QueueException (..)
  ) where

import           Control.Exception               (Exception (..), throwIO, try)
import           Control.Monad                   (unless, void)
import           Data.Aeson                      (FromJSON, ToJSON (..),
                                                  object, (.=))
import qualified Data.Aeson                      as A
import qualified Data.ByteString.Lazy            as BL
import           Data.Int                        (Int64)
import           Data.Text                       (Text)
import qualified Data.Text                       as T
import qualified Data.Text.Encoding              as TE
import           Data.Time.Clock                 (UTCTime)
import           Data.Time.Clock.POSIX           (posixSecondsToUTCTime)
import           Text.Read                       (readMaybe)

import           Cloudflare.Workers.Context      (Context)
import           Cloudflare.Workers.Env          (Env, EnvException (..))
import           Cloudflare.Workers.Internal     (lookupBinding)
import           Cloudflare.Workers.Internal.FFI

-- | A Queue producer binding.
newtype Queue = Queue JSVal

-- | A binding that is not a queue, or a call the runtime refused (a body
-- over the size limit, an invalid delay, a missing queue). The message is the
-- runtime's.
newtype QueueException = QueueException {queueMessage :: Text}
  deriving (Show)

instance Exception QueueException where
  displayException e = "queue: " <> T.unpack (queueMessage e)

-- | The Queue producer binding with this name. Throws 'EnvMissing' if absent
-- and 'QueueException' if the binding is something else.
queue :: Env -> Text -> IO Queue
queue env name =
  lookupBinding env name >>= \case
    Nothing -> throwIO (EnvMissing name)
    Just v -> do
      isQueue <- js_isQueue v
      unless isQueue (throwIO (QueueException ("binding " <> name <> " is not a queue")))
      pure (Queue v)

-- | Options for 'sendWith'.
data SendOptions = SendOptions
  { sendDelaySeconds :: Maybe Int
    -- ^ Seconds before the message is delivered, 0 to 86400.
  }
  deriving (Eq, Show)

-- | No delay.
defaultSendOptions :: SendOptions
defaultSendOptions = SendOptions Nothing

instance ToJSON SendOptions where
  toJSON o =
    object [ "delaySeconds" .= d | Just d <- [sendDelaySeconds o] ]

-- | Send one JSON message.
send :: ToJSON body => Queue -> body -> IO ()
send q body = sendWith q defaultSendOptions body

-- | Send one JSON message with options.
sendWith :: ToJSON body => Queue -> SendOptions -> body -> IO ()
sendWith (Queue q) opts body = do
  let payload = TE.decodeUtf8 (BL.toStrict (A.encode body))
      options = TE.decodeUtf8 (BL.toStrict (A.encode opts))
  void (callQueue (js_send q (textToJS payload) (textToJS options)))

-- | One message of a batch: its JSON body and optional delivery delay.
data BatchMessage body = BatchMessage
  { batchMessageBody :: body
  , batchMessageDelaySeconds :: Maybe Int
  }

instance ToJSON body => ToJSON (BatchMessage body) where
  toJSON m =
    object $
      ["body" .= batchMessageBody m]
        ++ ["delaySeconds" .= d | Just d <- [batchMessageDelaySeconds m]]

-- | Send a batch of messages (at most 100, 128 KB each, 256 KB in total).
sendBatch :: ToJSON body => Queue -> [BatchMessage body] -> IO ()
sendBatch q msgs = sendBatchWith q Nothing msgs

-- | 'sendBatch' with a delay that applies to every message in the batch.
sendBatchWith :: ToJSON body => Queue -> Maybe Int -> [BatchMessage body] -> IO ()
sendBatchWith (Queue q) delay msgs = do
  let payload =
        object $
          ["messages" .= msgs]
            ++ ["delaySeconds" .= d | Just d <- [delay]]
      json = TE.decodeUtf8 (BL.toStrict (A.encode payload))
  void (callQueue (js_sendBatch q (textToJS json)))

-- | Realtime metrics for the queue.
data QueueMetrics = QueueMetrics
  { backlogCount :: Int64
  , backlogBytes :: Int64
  , oldestMessageTimestamp :: Maybe UTCTime
  }
  deriving (Eq, Show)

instance FromJSON QueueMetrics where
  parseJSON = A.withObject "QueueMetrics" $ \o -> do
    count <- o A..: "backlogCount"
    bytes <- o A..: "backlogBytes"
    oldest <- o A..:? "oldestMessageTimestamp"
    pure
      QueueMetrics
        { backlogCount = count
        , backlogBytes = bytes
        , oldestMessageTimestamp = posixSecondsToUTCTime . (/ 1000) . fromIntegral <$> (oldest :: Maybe Integer)
        }

-- | The queue's realtime metrics.
metrics :: Queue -> IO QueueMetrics
metrics (Queue q) = do
  raw <- textFromJS <$> callQueue (js_metrics q)
  decode "metrics" raw

-- ---------------------------------------------------------------------------
-- Consumer
-- ---------------------------------------------------------------------------

-- | A queue handler: the batch and the per-batch 'Context'. A normal return
-- acks every message not already marked with 'ack' or 'retry': a message
-- marked 'retry' is redelivered, and one marked 'ack' is not. An exception
-- fails the batch, so messages not already acked are redelivered. 'ackAll'
-- and 'retryAll' apply to the whole batch regardless.
type Handler = Batch -> Context -> IO ()

-- | A batch of messages from one queue.
newtype Batch = Batch JSVal

-- | One message of a batch.
newtype Message = Message JSVal

-- | The name of the queue this batch came from.
batchQueue :: Batch -> IO Text
batchQueue (Batch b) = textFromJS <$> js_batchQueue b

-- | The messages in the batch.
batchMessages :: Batch -> IO [Message]
batchMessages (Batch b) = do
  n <- js_messageCount b
  traverse (\i -> Message <$> js_messageAt b i) [0 .. n - 1]

-- | Mark every message as delivered.
ackAll :: Batch -> IO ()
ackAll (Batch b) = void (callQueue (js_ackAll b))

-- | Mark every message to be retried in the next batch.
retryAll :: Batch -> IO ()
retryAll (Batch b) = void (callQueue (js_retryAll b))

-- | Mark every message to be retried after @delaySeconds@.
retryAllDelay :: Batch -> Int -> IO ()
retryAllDelay (Batch b) d = void (callQueue (js_retryAllDelay b d))

-- | The message's unique id.
messageId :: Message -> IO Text
messageId (Message m) = textFromJS <$> js_messageId m

-- | When the message was sent, in UTC.
messageTimestamp :: Message -> IO UTCTime
messageTimestamp (Message m) = do
  ms <- textFromJS <$> js_messageTimestamp m
  case readMaybe (T.unpack ms) :: Maybe Integer of
    Just n  -> pure (posixSecondsToUTCTime (fromIntegral n / 1000))
    Nothing -> fail ("queue: bad message timestamp " <> T.unpack ms)

-- | How many times delivery has been attempted, starting at 1.
messageAttempts :: Message -> IO Int
messageAttempts (Message m) = js_messageAttempts m

-- | Decode the message body (JSON, the default content type). A body that is
-- not JSON (bytes or a v8 message) or does not decode throws 'QueueException'.
messageBody :: FromJSON body => Message -> IO body
messageBody (Message m) = do
  raw <- textFromJS <$> callQueue (js_messageBody m)
  decode "message body" raw

-- | Mark the message as delivered.
ack :: Message -> IO ()
ack (Message m) = void (callQueue (js_ack m))

-- | Mark the message to be retried in the next batch.
retry :: Message -> IO ()
retry (Message m) = void (callQueue (js_retry m))

-- | Mark the message to be retried after @delaySeconds@.
retryDelay :: Message -> Int -> IO ()
retryDelay (Message m) d = void (callQueue (js_retryDelay m d))

-- ---------------------------------------------------------------------------
-- Errors and helpers
-- ---------------------------------------------------------------------------

callQueue :: IO a -> IO a
callQueue act = do
  result <- try (awaitJS act)
  either (throwIO . QueueException . jsErrorMessage) pure result

decode :: FromJSON a => Text -> Text -> IO a
decode what raw =
  either (throwIO . QueueException . (\e -> what <> ": " <> T.pack e)) pure
    (A.eitherDecodeStrict (TE.encodeUtf8 raw))

-- ---------------------------------------------------------------------------
-- Imports
-- ---------------------------------------------------------------------------

-- | A service binding is a Fetcher and answers any method name through RPC,
-- so it is excluded by its tag.
foreign import javascript unsafe "Object.prototype.toString.call($1) !== '[object Fetcher]' && typeof $1 === 'object' && $1 !== null && typeof $1.send === 'function' && typeof $1.sendBatch === 'function'"
  js_isQueue :: JSVal -> IO Bool

foreign import javascript safe "await $1.send(JSON.parse($2), JSON.parse($3));"
  js_send :: JSVal -> JSString -> JSString -> IO ()

foreign import javascript safe "const p = JSON.parse($2); await $1.sendBatch(p.messages, p.delaySeconds === undefined ? undefined : { delaySeconds: p.delaySeconds });"
  js_sendBatch :: JSVal -> JSString -> IO ()

foreign import javascript safe "const m = await $1.metrics(); return JSON.stringify({ backlogCount: m.backlogCount, backlogBytes: m.backlogBytes, oldestMessageTimestamp: m.oldestMessageTimestamp == null ? null : (m.oldestMessageTimestamp instanceof Date ? m.oldestMessageTimestamp.getTime() : Date.parse(m.oldestMessageTimestamp)) });"
  js_metrics :: JSVal -> IO JSString

foreign import javascript unsafe "$1.queue"
  js_batchQueue :: JSVal -> IO JSString

foreign import javascript unsafe "$1.messages.length"
  js_messageCount :: JSVal -> IO Int

foreign import javascript unsafe "$1.messages[$2]"
  js_messageAt :: JSVal -> Int -> IO JSVal

foreign import javascript safe "$1.ackAll()"
  js_ackAll :: JSVal -> IO ()

foreign import javascript safe "$1.retryAll()"
  js_retryAll :: JSVal -> IO ()

foreign import javascript safe "$1.retryAll({ delaySeconds: $2 })"
  js_retryAllDelay :: JSVal -> Int -> IO ()

foreign import javascript unsafe "$1.id"
  js_messageId :: JSVal -> IO JSString

foreign import javascript unsafe "String($1.timestamp instanceof Date ? $1.timestamp.getTime() : $1.timestamp)"
  js_messageTimestamp :: JSVal -> IO JSString

foreign import javascript unsafe "$1.attempts"
  js_messageAttempts :: JSVal -> IO Int

-- | A body that is not JSON (bytes, v8 types) is refused rather than
-- stringified into something that decodes: JSON.stringify turns a Uint8Array
-- into {"0":...} and a Map into {}.
foreign import javascript safe "const b = $1.body; if (b === undefined) return 'null'; if (b !== null && typeof b === 'object' && (b instanceof ArrayBuffer || ArrayBuffer.isView(b) || b instanceof Blob || b instanceof Map || b instanceof Set || b instanceof Date || b instanceof Error || b instanceof RegExp)) throw new TypeError('the message body is not JSON'); return JSON.stringify(b);"
  js_messageBody :: JSVal -> IO JSString

foreign import javascript safe "$1.ack()"
  js_ack :: JSVal -> IO ()

foreign import javascript safe "$1.retry()"
  js_retry :: JSVal -> IO ()

foreign import javascript safe "$1.retry({ delaySeconds: $2 })"
  js_retryDelay :: JSVal -> Int -> IO ()
