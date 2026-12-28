## Static scheduler policy seam: round-robin reference policy and weighted
## virtual-runtime fair policy. Policies are selected once at boot before the
## first non-boot task or preemption is enabled; there is no runtime hot-swap.

import ./timer

const
  MaxTasks* = 6
  TaskWeightDefault* = 1024'u32
  TaskWeightMax* = 65535'u32

type
  TaskId* = uint32

  SchedPolicyId* = enum
    spRoundRobin,
    spWeightedFair

  SchedDecision* = object
    nextId*: int
    deadlineNs*: uint64

  SchedAudit* = object
    decisions*: uint64
    sameTaskRepicks*: uint64
    rearms*: uint64
    selectRefusals*: uint64
    decisionLastTsc*: uint64
    decisionMaxTsc*: uint64
    switchLastTsc*: uint64
    switchMaxTsc*: uint64

var
  policyIdValue {.volatile.}: SchedPolicyId = spWeightedFair
  policyLocked {.volatile.}: bool = false

  roundRobinReady: uint32 = 0

  weightedReady: uint32 = 0
  weightedWeight: array[MaxTasks, uint64]
  weightedVruntime: array[MaxTasks, uint64]
  weightedLastInNs: array[MaxTasks, uint64]
  weightedHasLastIn: array[MaxTasks, bool]
  weightedLastMinVruntime: uint64 = 0

  decisionCountValue {.volatile.}: uint64 = 0
  sameTaskRepickCountValue {.volatile.}: uint64 = 0
  rearmCountValue {.volatile.}: uint64 = 0
  selectRefusalCountValue {.volatile.}: uint64 = 0
  decisionLastTscValue {.volatile.}: uint64 = 0
  decisionMaxTscValue {.volatile.}: uint64 = 0
  switchLastTscValue {.volatile.}: uint64 = 0
  switchMaxTscValue {.volatile.}: uint64 = 0

proc bitOf(id: int): uint32 {.inline.} =
  1'u32 shl id

proc satAdd(a, b: uint64): uint64 {.inline.} =
  if a > 0xFFFFFFFFFFFFFFFF'u64 - b:
    0xFFFFFFFFFFFFFFFF'u64
  else:
    a + b

proc mulDivSat(value, mul, divisor: uint64): uint64 =
  if divisor == 0'u64 or mul == 0'u64:
    return 0xFFFFFFFFFFFFFFFF'u64
  if value > (0xFFFFFFFFFFFFFFFF'u64 div mul):
    return 0xFFFFFFFFFFFFFFFF'u64
  (value * mul) div divisor

proc deadlineAfter(nowNs, quantumNs: uint64): uint64 {.inline.} =
  if quantumNs == 0'u64:
    0'u64
  else:
    satAdd(nowNs, quantumNs)

proc weightedMinActive(fallback: uint64): uint64 =
  var found = false
  var best = 0xFFFFFFFFFFFFFFFF'u64
  for i in 0 ..< int(MaxTasks):
    if (weightedReady and bitOf(i)) != 0'u32:
      if not found or weightedVruntime[i] < best:
        found = true
        best = weightedVruntime[i]
  if found: best else: fallback

proc schedPolicyInitialize*(bootId: TaskId, nowNs: uint64) =
  ## Reset policy state with bootId as the running boot task. Audit counters
  ## and the selected policy are preserved.
  roundRobinReady = 0'u32
  weightedReady = 0'u32
  weightedLastMinVruntime = 0'u64
  for i in 0 ..< int(MaxTasks):
    weightedWeight[i] = 0'u64
    weightedVruntime[i] = 0'u64
    weightedLastInNs[i] = 0'u64
    weightedHasLastIn[i] = false

  if bootId < TaskId(MaxTasks):
    let id = int(bootId)
    if policyIdValue == spRoundRobin:
      roundRobinReady = bitOf(id)
    else:
      weightedWeight[id] = uint64(TaskWeightDefault)
      weightedVruntime[id] = 0'u64
      weightedLastInNs[id] = nowNs
      weightedHasLastIn[id] = true
      weightedReady = bitOf(id)

proc schedSelectPolicy*(policy: SchedPolicyId): bool =
  ## Boot-time policy selection. Refused (and counted) once the scheduler has
  ## started (first non-boot task or preemption enable).
  if policyLocked:
    selectRefusalCountValue = selectRefusalCountValue + 1'u64
    return false
  policyIdValue = policy
  schedPolicyInitialize(0'u32, monotonicNsRaw())
  true

proc schedPolicyLockSelection*() {.inline.} =
  policyLocked = true

proc schedPolicyId*(): SchedPolicyId {.inline.} =
  policyIdValue

proc schedPolicyWeightOf*(id: TaskId): uint32 =
  ## Current effective weight of an active task, used when forking a child.
  if id >= TaskId(MaxTasks) or policyIdValue == spRoundRobin:
    return TaskWeightDefault
  let w = weightedWeight[int(id)]
  if w == 0'u64 or w > uint64(TaskWeightMax):
    TaskWeightDefault
  else:
    uint32(w)

proc schedPolicyOnSpawn*(id: TaskId, weight: uint32, nowNs: uint64) =
  if id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  let bit = bitOf(slot)
  if policyIdValue == spRoundRobin:
    roundRobinReady = roundRobinReady or bit
    return

  var w = uint64(weight)
  if w == 0'u64:
    w = uint64(TaskWeightDefault)
  elif w > uint64(TaskWeightMax):
    w = uint64(TaskWeightMax)
  weightedWeight[slot] = w
  let floor = weightedMinActive(weightedLastMinVruntime)
  weightedVruntime[slot] = floor
  weightedLastInNs[slot] = nowNs
  weightedHasLastIn[slot] = false
  weightedLastMinVruntime = floor
  weightedReady = weightedReady or bit

proc schedPolicyOnWake*(id: TaskId, nowNs: uint64) =
  if id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  let bit = bitOf(slot)
  if policyIdValue == spRoundRobin:
    roundRobinReady = roundRobinReady or bit
    return

  discard nowNs
  let floor = weightedMinActive(weightedLastMinVruntime)
  if weightedVruntime[slot] < floor:
    weightedVruntime[slot] = floor
  weightedLastInNs[slot] = nowNs
  weightedHasLastIn[slot] = false
  weightedLastMinVruntime = floor
  weightedReady = weightedReady or bit

proc schedPolicyOnBlock*(id: TaskId) =
  if id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  let bit = bitOf(slot)
  if policyIdValue == spRoundRobin:
    roundRobinReady = roundRobinReady and not bit
    return
  weightedReady = weightedReady and not bit
  weightedHasLastIn[slot] = false
  weightedLastMinVruntime = weightedMinActive(weightedLastMinVruntime)

proc schedPolicyOnDone*(id: TaskId) =
  if id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  let bit = bitOf(slot)
  if policyIdValue == spRoundRobin:
    roundRobinReady = roundRobinReady and not bit
    return
  weightedReady = weightedReady and not bit
  weightedWeight[slot] = 0'u64
  weightedVruntime[slot] = 0'u64
  weightedLastInNs[slot] = 0'u64
  weightedHasLastIn[slot] = false
  weightedLastMinVruntime = weightedMinActive(weightedLastMinVruntime)

proc schedAnyReadyExcept*(id: TaskId): bool =
  ## True when any task other than `id` is currently runnable. Used by the boot
  ## idle loop so it never sleeps while another task is waiting for CPU.
  if id >= TaskId(MaxTasks):
    return false
  let mask =
    if policyIdValue == spRoundRobin: roundRobinReady
    else: weightedReady
  (mask and not bitOf(int(id))) != 0'u32

proc schedPolicyOnSwitchOut*(id: TaskId, nowNs: uint64) =
  if policyIdValue != spWeightedFair or id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  if not weightedHasLastIn[slot]:
    return
  let started = weightedLastInNs[slot]
  weightedHasLastIn[slot] = false
  let elapsed = if nowNs > started: nowNs - started else: 0'u64
  let weight = if weightedWeight[slot] == 0'u64:
      uint64(TaskWeightDefault) else: weightedWeight[slot]
  let delta = mulDivSat(elapsed, uint64(TaskWeightDefault), weight)
  weightedVruntime[slot] = satAdd(weightedVruntime[slot], delta)
  weightedLastMinVruntime = weightedMinActive(weightedLastMinVruntime)

proc schedPolicyOnSwitchIn*(id: TaskId, nowNs: uint64) =
  if policyIdValue != spWeightedFair or id >= TaskId(MaxTasks):
    return
  let slot = int(id)
  weightedLastInNs[slot] = nowNs
  weightedHasLastIn[slot] = true

proc schedPolicyDecide*(currentId: TaskId, nowNs, quantumNs: uint64):
    SchedDecision =
  let deadline = deadlineAfter(nowNs, quantumNs)
  if policyIdValue == spRoundRobin:
    if roundRobinReady == 0'u32:
      return SchedDecision(nextId: -1, deadlineNs: 0'u64)
    let after = if currentId < TaskId(MaxTasks): int(currentId) else: 0
    for step in 1 .. int(MaxTasks):
      let idx = (after + step) mod int(MaxTasks)
      if (roundRobinReady and bitOf(idx)) != 0'u32:
        return SchedDecision(nextId: idx, deadlineNs: deadline)
    return SchedDecision(nextId: -1, deadlineNs: 0'u64)

  if weightedReady == 0'u32:
    return SchedDecision(nextId: -1, deadlineNs: 0'u64)
  var best = -1
  var bestVruntime = 0xFFFFFFFFFFFFFFFF'u64
  for i in 0 ..< int(MaxTasks):
    if (weightedReady and bitOf(i)) != 0'u32:
      if best < 0 or weightedVruntime[i] < bestVruntime:
        best = i
        bestVruntime = weightedVruntime[i]
  weightedLastMinVruntime = bestVruntime
  SchedDecision(nextId: best, deadlineNs: deadline)

proc schedPolicyNoteDecision*(sameTask: bool, costTsc: uint64) =
  decisionCountValue = decisionCountValue + 1'u64
  if sameTask:
    sameTaskRepickCountValue = sameTaskRepickCountValue + 1'u64
  decisionLastTscValue = costTsc
  if costTsc > decisionMaxTscValue:
    decisionMaxTscValue = costTsc

proc schedPolicyNoteRearm*() =
  rearmCountValue = rearmCountValue + 1'u64

proc schedPolicyNoteSwitchCost*(costTsc: uint64) =
  switchLastTscValue = costTsc
  if costTsc > switchMaxTscValue:
    switchMaxTscValue = costTsc

proc schedAuditSnapshot*(): SchedAudit =
  result = SchedAudit(
    decisions: decisionCountValue,
    sameTaskRepicks: sameTaskRepickCountValue,
    rearms: rearmCountValue,
    selectRefusals: selectRefusalCountValue,
    decisionLastTsc: decisionLastTscValue,
    decisionMaxTsc: decisionMaxTscValue,
    switchLastTsc: switchLastTscValue,
    switchMaxTsc: switchMaxTscValue)
