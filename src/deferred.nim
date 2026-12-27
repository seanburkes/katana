## Bounded, allocation-free deferred work queue.
##
## Interrupt handlers enqueue a callback and timestamp; task context drains the
## FIFO. Enqueue is protected by the IRQ guard and wakes any task blocked on the
## queue. The queue is capacity-bounded; overflow is reported and counted rather
## than silently growing or allocating. Draining from interrupt context is
## refused so user callbacks cannot accidentally run in an ISR.

import ./exceptions
import ./tasks

const
  DeferredCapacity* = 16

type
  DeferredCallback* = proc(ctx: pointer, enqueueTsc: uint64) {.nimcall.}

  DeferredAudit* = object
    depth*: int
    enqueuedTotal*: uint64
    drainedTotal*: uint64
    overflowCount*: uint64
    invalidCount*: uint64
    drainInIrqRefusals*: uint64
    drainCalls*: uint64
    maxDepth*: int
    lastQueueDelayTsc*: uint64
    lastCallbackTsc*: uint64

  DeferredItem = object
    callback: DeferredCallback
    ctx: pointer
    enqueueTsc: uint64

  DeferredQueue = object
    items: array[DeferredCapacity, DeferredItem]
    head: int
    tail: int
    count: int

var
  queue: DeferredQueue
  audit: DeferredAudit

proc deferredEnqueue*(callback: DeferredCallback, ctx: pointer,
    enqueueTsc: uint64 = 0'u64): bool =
  if callback.isNil:
    audit.invalidCount = audit.invalidCount + 1'u64
    return false
  let stamp = if enqueueTsc == 0'u64: readTsc() else: enqueueTsc
  var guard = irqLock()
  if queue.count >= DeferredCapacity:
    audit.overflowCount = audit.overflowCount + 1'u64
    irqUnlock(guard)
    return false
  let slot = queue.tail
  queue.items[slot] = DeferredItem(
    callback: callback,
    ctx: ctx,
    enqueueTsc: stamp)
  queue.tail = (slot + 1) mod DeferredCapacity
  queue.count = queue.count + 1
  if queue.count > audit.maxDepth:
    audit.maxDepth = queue.count
  audit.enqueuedTotal = audit.enqueuedTotal + 1'u64
  discard taskWakeAll(cast[pointer](addr queue))
  irqUnlock(guard)
  true

proc deferredDrain*(maxItems: int): int =
  ## Drain up to maxItems FIFO entries in task context. Callbacks run with no
  ## queue lock held and may enqueue more work or block/wake tasks.
  if maxItems <= 0:
    return 0
  if irqInInterruptContext():
    audit.drainInIrqRefusals = audit.drainInIrqRefusals + 1'u64
    return 0
  var processed = 0
  while processed < maxItems:
    var item: DeferredItem
    var guard = irqLock()
    if queue.count == 0:
      irqUnlock(guard)
      break
    item = queue.items[queue.head]
    queue.items[queue.head] = DeferredItem()
    queue.head = (queue.head + 1) mod DeferredCapacity
    queue.count = queue.count - 1
    irqUnlock(guard)

    let start = readTsc()
    let delay = if start >= item.enqueueTsc: start - item.enqueueTsc else: 0'u64
    audit.lastQueueDelayTsc = delay
    item.callback(item.ctx, item.enqueueTsc)
    let done = readTsc()
    audit.lastCallbackTsc = if done >= start: done - start else: 0'u64
    audit.drainedTotal = audit.drainedTotal + 1'u64
    inc processed
  audit.drainCalls = audit.drainCalls + 1'u64
  processed

proc deferredBlockUntilWork*(): bool =
  ## Block the current task until at least one item is queued. The caller must
  ## not be in interrupt context; the queue lock closes the check/sleep race.
  if irqInInterruptContext():
    audit.drainInIrqRefusals = audit.drainInIrqRefusals + 1'u64
    return false
  var guard = irqLock()
  while queue.count == 0:
    taskBlockCurrent(cast[pointer](addr queue))
  irqUnlock(guard)
  true

proc deferredCount*(): int =
  var guard = irqLock()
  result = queue.count
  irqUnlock(guard)

proc deferredAuditSnapshot*(): DeferredAudit =
  var guard = irqLock()
  result = audit
  result.depth = queue.count
  irqUnlock(guard)
