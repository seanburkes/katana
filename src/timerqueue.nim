## Fixed-capacity, allocation-free timer deadline queue.
##
## Entries are kept in insertion-ordered slots and selected by (deadline,
## insertion order), so equal deadlines run in the order they were queued and
## update moves an entry behind existing entries with the same new deadline.

const
  TimerQueueCapacity* = 16

type
  TimerCallback* = proc(ctx: pointer) {.nimcall.}
  TimerToken* = uint32

  TimerQueueItem* = object
    token*: TimerToken
    deadlineNs*: uint64
    callback*: TimerCallback
    ctx*: pointer

  TimerQueueEntry = object
    active: bool
    token: TimerToken
    deadlineNs: uint64
    callback: TimerCallback
    ctx: pointer
    order: uint64

  TimerQueue* = object
    entries: array[TimerQueueCapacity, TimerQueueEntry]
    nextToken: TimerToken
    nextOrder: uint64
    activeCount: int

proc initTimerQueue*(q: var TimerQueue) =
  q = TimerQueue()
  q.nextToken = 1'u32
  q.nextOrder = 1'u64
  q.activeCount = 0

proc tokenActive(q: var TimerQueue, token: TimerToken): bool =
  for i in 0 ..< TimerQueueCapacity:
    if q.entries[i].active and q.entries[i].token == token:
      return true
  false

proc allocToken(q: var TimerQueue): TimerToken =
  var tries = 0
  while tries <= TimerQueueCapacity:
    let token = q.nextToken
    inc q.nextToken
    if q.nextToken == 0'u32:
      q.nextToken = 1'u32
    if token != 0'u32 and not tokenActive(q, token):
      return token
    inc tries
  0'u32

proc allocOrder(q: var TimerQueue): uint64 =
  result = q.nextOrder
  inc q.nextOrder
  if q.nextOrder == 0'u64:
    q.nextOrder = 1'u64

proc timerQueueInsert*(q: var TimerQueue, deadlineNs: uint64,
    callback: TimerCallback, ctx: pointer): TimerToken =
  if callback.isNil:
    return 0'u32
  var slot = -1
  for i in 0 ..< TimerQueueCapacity:
    if not q.entries[i].active:
      slot = i
      break
  if slot < 0:
    return 0'u32
  let token = allocToken(q)
  if token == 0'u32:
    return 0'u32
  q.entries[slot] = TimerQueueEntry(
    active: true,
    token: token,
    deadlineNs: deadlineNs,
    callback: callback,
    ctx: ctx,
    order: allocOrder(q))
  inc q.activeCount
  token

proc findTokenSlot(q: var TimerQueue, token: TimerToken): int =
  if token == 0'u32:
    return -1
  for i in 0 ..< TimerQueueCapacity:
    if q.entries[i].active and q.entries[i].token == token:
      return i
  -1

proc timerQueueCancel*(q: var TimerQueue, token: TimerToken): bool =
  let slot = findTokenSlot(q, token)
  if slot < 0:
    return false
  q.entries[slot].active = false
  q.entries[slot].callback = nil
  q.entries[slot].ctx = nil
  dec q.activeCount
  true

proc timerQueueUpdate*(q: var TimerQueue, token: TimerToken,
    newDeadlineNs: uint64): bool =
  let slot = findTokenSlot(q, token)
  if slot < 0:
    return false
  q.entries[slot].deadlineNs = newDeadlineNs
  q.entries[slot].order = allocOrder(q)
  true

proc betterEntry(a, b: TimerQueueEntry): bool =
  if a.deadlineNs != b.deadlineNs:
    a.deadlineNs < b.deadlineNs
  else:
    a.order < b.order

proc findNextSlot(q: var TimerQueue): int =
  var best = -1
  for i in 0 ..< TimerQueueCapacity:
    if not q.entries[i].active:
      continue
    if best < 0 or betterEntry(q.entries[i], q.entries[best]):
      best = i
  best

proc timerQueueCount*(q: var TimerQueue): int {.inline.} =
  q.activeCount

proc timerQueueNextDeadline*(q: var TimerQueue, deadlineNs: var uint64): bool =
  let slot = findNextSlot(q)
  if slot < 0:
    return false
  deadlineNs = q.entries[slot].deadlineNs
  true

proc timerQueuePopExpired*(q: var TimerQueue, nowNs: uint64,
    item: var TimerQueueItem): bool =
  var best = -1
  for i in 0 ..< TimerQueueCapacity:
    let entry = q.entries[i]
    if not entry.active or entry.deadlineNs > nowNs:
      continue
    if best < 0 or betterEntry(entry, q.entries[best]):
      best = i
  if best < 0:
    return false
  let entry = q.entries[best]
  item = TimerQueueItem(
    token: entry.token,
    deadlineNs: entry.deadlineNs,
    callback: entry.callback,
    ctx: entry.ctx)
  q.entries[best].active = false
  q.entries[best].callback = nil
  q.entries[best].ctx = nil
  dec q.activeCount
  true

proc timerQueueSetNextTokenForTest*(q: var TimerQueue, next: TimerToken) =
  q.nextToken = next
