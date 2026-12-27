## Pure notification policy and completion-observability model.
##
## The policy state machine decides, per request, whether a queue should keep
## polling for a completion or switch to waiting on its owned interrupt. The
## counter helpers are pure so deterministic tests can inject timestamps and
## prove that saturating arithmetic, histogram bounds, and elapsed-time
## clamping behave without touching hardware or allocating.

const
  NotifyHistogramBuckets* = 8
  NotifyLatencyMaxTsc* = 10_000_000_000'u64
  DefaultHybridPollBudget* = 4096'u32

type
  NotifyMode* = enum
    nmPoll,
    nmInterrupt,
    nmHybrid

  NotifyPath* = enum
    npNone,
    npPoll,
    npInterrupt

  NotifyPhase* = enum
    nphPollWindow,
    nphInterruptWait,
    nphComplete

  NotifyDecision* = enum
    ndPoll,
    ndWaitInterrupt,
    ndComplete

  NotifyState* = object
    mode*: NotifyMode
    phase*: NotifyPhase
    pollBudget*: uint32
    spinsUsed*: uint32
    path*: NotifyPath

  NotifyStats* = object
    requestCount*: uint64
    completedCount*: uint64
    timeoutCount*: uint64
    errorCount*: uint64
    pollPathCount*: uint64
    interruptPathCount*: uint64
    hybridFallbackCount*: uint64
    pollSpinsTotal*: uint64
    interruptCount*: uint64
    lastSubmitTsc*: uint64
    lastFirstCompletionTsc*: uint64
    lastDeferredCompletionTsc*: uint64
    lastPollSpins*: uint32
    lastUsedIndex*: uint16
    maxUsedIndex*: uint16
    lastTopHalfTsc*: uint64
    maxTopHalfTsc*: uint64
    lastIrqToCompletionTsc*: uint64
    maxIrqToCompletionTsc*: uint64
    lastWakeToCompletionTsc*: uint64
    maxWakeToCompletionTsc*: uint64
    lastRequestLatencyTsc*: uint64
    maxRequestLatencyTsc*: uint64
    latencyHistogram*: array[NotifyHistogramBuckets, uint64]
    histogramSkipped*: uint64

proc notifyElapsed*(startTsc, endTsc: uint64): uint64 {.inline.} =
  ## Clamp reversed or equal timestamps to zero rather than underflowing.
  if endTsc >= startTsc:
    endTsc - startTsc
  else:
    0'u64

proc notifySatAdd*(value, delta: uint64): uint64 {.inline.} =
  if delta > 0xFFFFFFFFFFFFFFFF'u64 - value:
    0xFFFFFFFFFFFFFFFF'u64
  else:
    value + delta

proc notifyLatencyBucket*(durationTsc: uint64): int =
  const Bounds = [
    1_000'u64,
    10_000'u64,
    100_000'u64,
    1_000_000'u64,
    10_000_000'u64,
    100_000_000'u64,
    1_000_000_000'u64,
    NotifyLatencyMaxTsc]
  for i in 0 ..< NotifyHistogramBuckets:
    if durationTsc <= Bounds[i]:
      return i
  -1

proc notifyRecordLatency*(stats: var NotifyStats,
    durationTsc: uint64): int =
  result = notifyLatencyBucket(durationTsc)
  if result < 0:
    stats.histogramSkipped = notifySatAdd(stats.histogramSkipped, 1'u64)
  else:
    stats.latencyHistogram[result] =
      notifySatAdd(stats.latencyHistogram[result], 1'u64)

proc notifyBeginRequest*(mode: NotifyMode,
    pollBudget: uint32 = DefaultHybridPollBudget): NotifyState =
  result.mode = mode
  result.pollBudget = pollBudget
  result.spinsUsed = 0'u32
  result.path = npNone
  case mode
  of nmPoll:
    result.phase = nphPollWindow
  of nmInterrupt:
    result.phase = nphInterruptWait
  of nmHybrid:
    result.phase =
      if pollBudget == 0'u32: nphInterruptWait else: nphPollWindow

proc notifyStep*(state: var NotifyState, completed: bool): NotifyDecision =
  ## Advance one observation of a request. In poll/hybrid poll windows a false
  ## `completed` consumes one poll spin; hybrid switches to interrupt wait only
  ## after its configured budget is exhausted. Completion records which path
  ## actually observed it.
  if state.phase == nphComplete:
    return ndComplete
  if completed:
    state.path =
      if state.phase == nphInterruptWait: npInterrupt else: npPoll
    state.phase = nphComplete
    return ndComplete
  if state.phase == nphInterruptWait:
    return ndWaitInterrupt
  if state.mode == nmHybrid:
    if state.spinsUsed >= state.pollBudget:
      state.phase = nphInterruptWait
      return ndWaitInterrupt
    if state.spinsUsed < 0xFFFFFFFF'u32:
      state.spinsUsed = state.spinsUsed + 1'u32
    return ndPoll
  if state.spinsUsed < 0xFFFFFFFF'u32:
    state.spinsUsed = state.spinsUsed + 1'u32
  ndPoll

proc notifyRecordRequest*(stats: var NotifyStats, submitTsc: uint64) =
  stats.requestCount = notifySatAdd(stats.requestCount, 1'u64)
  stats.lastSubmitTsc = submitTsc
  stats.lastFirstCompletionTsc = 0'u64
  stats.lastDeferredCompletionTsc = 0'u64
  stats.lastPollSpins = 0'u32
  stats.lastUsedIndex = 0'u16
  stats.lastTopHalfTsc = 0'u64
  stats.lastIrqToCompletionTsc = 0'u64
  stats.lastWakeToCompletionTsc = 0'u64
  stats.lastRequestLatencyTsc = 0'u64

proc notifyRecordPollSpins*(stats: var NotifyStats, spins: uint32) =
  stats.lastPollSpins = spins
  stats.pollSpinsTotal =
    notifySatAdd(stats.pollSpinsTotal, uint64(spins))

proc notifyRecordTopHalf*(stats: var NotifyStats, durationTsc: uint64) =
  stats.lastTopHalfTsc = durationTsc
  if durationTsc > stats.maxTopHalfTsc:
    stats.maxTopHalfTsc = durationTsc

proc notifyRecordInterruptToCompletion*(stats: var NotifyStats,
    durationTsc: uint64) =
  stats.lastIrqToCompletionTsc = durationTsc
  if durationTsc > stats.maxIrqToCompletionTsc:
    stats.maxIrqToCompletionTsc = durationTsc

proc notifyRecordWakeToCompletion*(stats: var NotifyStats,
    durationTsc: uint64) =
  stats.lastWakeToCompletionTsc = durationTsc
  if durationTsc > stats.maxWakeToCompletionTsc:
    stats.maxWakeToCompletionTsc = durationTsc

proc notifyRecordCompletion*(stats: var NotifyStats, path: NotifyPath,
    failed: bool, submitTsc, completionTsc: uint64, usedIndex: uint16) =
  if failed:
    stats.errorCount = notifySatAdd(stats.errorCount, 1'u64)
  else:
    stats.completedCount = notifySatAdd(stats.completedCount, 1'u64)
  if path == npPoll:
    stats.pollPathCount = notifySatAdd(stats.pollPathCount, 1'u64)
  elif path == npInterrupt:
    stats.interruptPathCount = notifySatAdd(stats.interruptPathCount, 1'u64)
  let orderedCompletion =
    if completionTsc >= submitTsc: completionTsc else: submitTsc
  stats.lastFirstCompletionTsc = orderedCompletion
  stats.lastUsedIndex = usedIndex
  if usedIndex > stats.maxUsedIndex:
    stats.maxUsedIndex = usedIndex
  let latency = notifyElapsed(submitTsc, orderedCompletion)
  stats.lastRequestLatencyTsc = latency
  if latency > stats.maxRequestLatencyTsc:
    stats.maxRequestLatencyTsc = latency
  discard notifyRecordLatency(stats, latency)

proc notifyRecordTimeout*(stats: var NotifyStats) =
  stats.timeoutCount = notifySatAdd(stats.timeoutCount, 1'u64)

proc notifySnapshotElapsedValid*(stats: NotifyStats): bool =
  ## Snapshot invariant: recorded elapsed fields never underflow and a completed
  ## request's first-completion timestamp is not before its submit timestamp.
  if stats.lastSubmitTsc != 0'u64 and stats.lastFirstCompletionTsc != 0'u64 and
      stats.lastFirstCompletionTsc < stats.lastSubmitTsc:
    return false
  if stats.lastRequestLatencyTsc > stats.maxRequestLatencyTsc:
    return false
  if stats.lastTopHalfTsc > stats.maxTopHalfTsc:
    return false
  if stats.lastIrqToCompletionTsc > stats.maxIrqToCompletionTsc:
    return false
  if stats.lastWakeToCompletionTsc > stats.maxWakeToCompletionTsc:
    return false
  true
