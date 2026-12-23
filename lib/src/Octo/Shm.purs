-- | Shared-memory (`mmap`) helper for passing multi-MB `Bytes` buffers across
-- | co-located Mode A runtimes by sending only a tiny `ShmRef` descriptor over UDS.
module Octo.Shm
  ( ShmRef
  , shmWrite
  , shmRead
  , shmUnlink
  , withShm
  ) where

import Prelude

import Effect (Effect)
import Octo (Bytes, On, makeOn, runOnCallback)
import Octo.Runtime (ShmRefRaw, shmReadImpl, shmUnlinkImpl, shmWriteImpl)

-- | Wire-serializable shared-memory descriptor (~45 bytes over UDS regardless of payload size).
type ShmRef = ShmRefRaw

shmWrite :: Bytes -> Effect ShmRef
shmWrite = shmWriteImpl

shmRead :: ShmRef -> Effect Bytes
shmRead = shmReadImpl

shmUnlink :: ShmRef -> Effect Unit
shmUnlink = shmUnlinkImpl

-- | Write `Bytes` to a shared-memory backing file, pass its tiny `ShmRef` to `body`,
-- | and unlink the backing file once `body` completes (whether it succeeds or fails).
withShm :: forall t a. Bytes -> (ShmRef -> On t a) -> On t a
withShm bytes body = makeOn \k -> do
  ref <- shmWrite bytes
  runOnCallback (body ref) \res -> do
    shmUnlink ref
    k res
