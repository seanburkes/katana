## Fixed-capacity single-producer/single-consumer message queues with explicit
## acquire/release index publication and task blocking on full/empty.

import ./exceptions
import ./tasks

const
  MaxMessageQueueCapacity* = 8

type
  IpcMessage* = object
    kind*: uint32
    value*: uint64

  MessageQueueStatus* = enum
    mqOk,
    mqFull,
    mqEmpty,
    mqInvalid

  MessageQueue* = object
    capacity*: uint32
    mask*: uint32
    buf*: array[MaxMessageQueueCapacity, IpcMessage]
    head*: uint32 # consumer-owned
    tail*: uint32 # producer-owned

proc katanaStoreReleaseU32(p: ptr uint32, value: uint32)
  {.importc: "katana_store_release_u32", cdecl.}
proc katanaLoadAcquireU32(p: ptr uint32): uint32
  {.importc: "katana_load_acquire_u32", cdecl.}

proc loadAcquire32*(p: ptr uint32): uint32 {.inline.} =
  katanaLoadAcquireU32(p)

proc storeRelease32*(p: ptr uint32, value: uint32) {.inline.} =
  katanaStoreReleaseU32(p, value)

proc isPowerOfTwo(value: uint32): bool {.inline.} =
  value != 0'u32 and (value and (value - 1'u32)) == 0'u32

proc initMessageQueue*(q: var MessageQueue, capacity: uint32): bool =
  if not isPowerOfTwo(capacity) or capacity > uint32(MaxMessageQueueCapacity):
    q = MessageQueue()
    return false
  q = MessageQueue()
  q.capacity = capacity
  q.mask = capacity - 1'u32
  true

proc mqCount*(q: var MessageQueue): uint32 =
  if q.capacity == 0'u32:
    return 0'u32
  let tail = loadAcquire32(addr q.tail)
  let head = loadAcquire32(addr q.head)
  tail - head

proc mqTrySend*(q: var MessageQueue, msg: IpcMessage): MessageQueueStatus =
  if q.capacity == 0'u32:
    return mqInvalid
  let tail = loadAcquire32(addr q.tail)
  let head = loadAcquire32(addr q.head)
  if tail - head >= q.capacity:
    return mqFull
  q.buf[int(tail and q.mask)] = msg
  storeRelease32(addr q.tail, tail + 1'u32)
  mqOk

proc mqTryRecv*(q: var MessageQueue, msg: var IpcMessage): MessageQueueStatus =
  if q.capacity == 0'u32:
    return mqInvalid
  let tail = loadAcquire32(addr q.tail)
  let head = loadAcquire32(addr q.head)
  if head == tail:
    return mqEmpty
  msg = q.buf[int(head and q.mask)]
  storeRelease32(addr q.head, head + 1'u32)
  mqOk

proc mqSendBlocking*(q: var MessageQueue, msg: IpcMessage): MessageQueueStatus =
  while true:
    var guard = irqLock()
    let status = mqTrySend(q, msg)
    if status == mqOk:
      discard taskWakeAll(cast[pointer](addr q))
      irqUnlock(guard)
      return mqOk
    if status != mqFull:
      irqUnlock(guard)
      return status
    taskBlockCurrent(cast[pointer](addr q))
    irqUnlock(guard)

proc mqRecvBlocking*(q: var MessageQueue,
    msg: var IpcMessage): MessageQueueStatus =
  while true:
    var guard = irqLock()
    let status = mqTryRecv(q, msg)
    if status == mqOk:
      discard taskWakeAll(cast[pointer](addr q))
      irqUnlock(guard)
      return mqOk
    if status != mqEmpty:
      irqUnlock(guard)
      return status
    taskBlockCurrent(cast[pointer](addr q))
    irqUnlock(guard)
