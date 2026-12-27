## Scheduler policy seam and weighted fair sharing self-test: deterministic
## synthetic-time policy checks plus boot-time selection and timer re-arm tests.

import ./exceptions
import ./serial
import ./tasks
import ./scheduler
import ./timer

const
  KatanaSchedTest {.intdefine.} = -1
  KatanaSchedPolicy {.intdefine.} = 1
  SchedQuantumNs = 2_000_000'u64
  SchedPreemptWorkNs = 20_000_000'u64
  SliceNs = 1_000'u64
  MaxTestYields = 200_000

var
  singleWaiter: uint64 = 0'u64
  singleTargetTicks {.volatile.}: uint64 = 0'u64
  preemptProgress0 {.volatile.}: uint64 = 0'u64
  preemptProgress1 {.volatile.}: uint64 = 0'u64
  preemptSawPeer0 {.volatile.}: bool = false
  preemptSawPeer1 {.volatile.}: bool = false
  preemptDone {.volatile.}: uint32 = 0'u32

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc schedTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: SCHED FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc writeU64(value: uint64) =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    discard serial.writeByte(uint8(ord('0')))
    return
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    discard serial.writeByte(digits[count])

proc reportAudit(policyId: SchedPolicyId, audit: SchedAudit) =
  discard serial.writeString("SCHED: policy=")
  if policyId == spWeightedFair:
    discard serial.writeString("weighted-fair")
  else:
    discard serial.writeString("round-robin")
  discard serial.writeString(" decisions=")
  writeU64(audit.decisions)
  discard serial.writeString(" sameRepicks=")
  writeU64(audit.sameTaskRepicks)
  discard serial.writeString(" rearms=")
  writeU64(audit.rearms)
  discard serial.writeString(" selectRefusals=")
  writeU64(audit.selectRefusals)
  discard serial.writeString(" decisionMaxTsc=")
  writeU64(audit.decisionMaxTsc)
  discard serial.writeString(" switchMaxTsc=")
  writeU64(audit.switchMaxTsc)
  discard serial.writeString("\n")

proc absDiffU32(a, b: uint32): uint32 {.inline.} =
  if a >= b: a - b else: b - a

proc resetSynthetic(nowNs: uint64 = 0'u64) =
  schedPolicyInitialize(0'u32, nowNs)

proc clearCounts(counts: var array[MaxTasks, uint32]) =
  for i in 0 ..< int(MaxTasks):
    counts[i] = 0'u32

proc testRoundRobinPolicy() =
  resetSynthetic()
  schedPolicyOnSpawn(1'u32, TaskWeightDefault, 0'u64)
  schedPolicyOnSpawn(2'u32, TaskWeightDefault, 0'u64)
  var d = schedPolicyDecide(0'u32, 0'u64, SliceNs)
  if d.nextId != 1 or d.deadlineNs != SliceNs:
    schedTestFail("round-robin first pick or deadline mismatch")
  d = schedPolicyDecide(1'u32, SliceNs, SliceNs)
  if d.nextId != 2 or d.deadlineNs != 2'u64 * SliceNs:
    schedTestFail("round-robin second pick mismatch")
  d = schedPolicyDecide(2'u32, 2'u64 * SliceNs, SliceNs)
  if d.nextId != 0:
    schedTestFail("round-robin third pick did not wrap to boot task")

  schedPolicyOnBlock(1'u32)
  d = schedPolicyDecide(0'u32, 3'u64 * SliceNs, SliceNs)
  if d.nextId != 2:
    schedTestFail("round-robin did not skip a blocked task")
  schedPolicyOnWake(1'u32, 3'u64 * SliceNs)
  d = schedPolicyDecide(2'u32, 3'u64 * SliceNs, SliceNs)
  if d.nextId != 0:
    schedTestFail("round-robin wake ordering mismatch")

  schedPolicyOnBlock(1'u32)
  schedPolicyOnBlock(2'u32)
  d = schedPolicyDecide(0'u32, 4'u64 * SliceNs, SliceNs)
  if d.nextId != 0:
    schedTestFail("round-robin did not re-pick the sole runnable task")
  d = schedPolicyDecide(0'u32, 4'u64 * SliceNs, 0'u64)
  if d.deadlineNs != 0'u64:
    schedTestFail("round-robin returned a deadline with zero quantum")

proc stepWeighted(cur: var int, now: var uint64,
    counts: var array[MaxTasks, uint32], quantumNs: uint64): uint64 =
  now = now + SliceNs
  schedPolicyOnSwitchOut(TaskId(cur), now)
  let d = schedPolicyDecide(TaskId(cur), now, quantumNs)
  if d.nextId < 0 or d.nextId >= int(MaxTasks):
    schedTestFail("weighted policy returned an invalid task")
  counts[cur] = counts[cur] + 1'u32
  cur = d.nextId
  schedPolicyOnSwitchIn(TaskId(cur), now)
  d.deadlineNs

proc testWeightedFairPolicy() =
  # Equal weights: deterministic alternation and equal patience.
  resetSynthetic()
  schedPolicyOnSpawn(1'u32, TaskWeightDefault, 0'u64)
  var counts: array[MaxTasks, uint32]
  var now = 0'u64
  var cur = 0
  schedPolicyOnSwitchIn(0'u32, 0'u64)
  for _ in 0 ..< 100:
    let deadline = stepWeighted(cur, now, counts, SliceNs)
    if deadline != now + SliceNs:
      schedTestFail("weighted policy deadline did not advance with slices")
  if counts[0] != 50'u32 or counts[1] != 50'u32:
    schedTestFail("equal-weight share mismatch")
  if counts[0] + counts[1] != 100'u32:
    schedTestFail("equal-weight slice accounting mismatch")

  # Unequal weights 1:2 produce proportional share (2:1) and lag stays bounded.
  resetSynthetic()
  schedPolicyOnSpawn(1'u32, 2048'u32, 0'u64)
  clearCounts(counts)
  now = 0'u64
  cur = 0
  schedPolicyOnSwitchIn(0'u32, 0'u64)
  for _ in 0 ..< 300:
    discard stepWeighted(cur, now, counts, SliceNs)
  if absDiffU32(counts[0], 100'u32) > 2'u32 or
      absDiffU32(counts[1], 200'u32) > 2'u32:
    schedTestFail("weighted 1:2 share outside tolerance")
  if counts[0] + counts[1] != 300'u32:
    schedTestFail("weighted slice accounting mismatch")

  # All slots run with no starvation when weights are equal.
  resetSynthetic()
  for id in 1 ..< int(MaxTasks):
    schedPolicyOnSpawn(TaskId(id), TaskWeightDefault, 0'u64)
  clearCounts(counts)
  var lastRun: array[MaxTasks, int]
  var maxGap = 0
  for i in 0 ..< int(MaxTasks):
    lastRun[i] = -1
  now = 0'u64
  cur = 0
  schedPolicyOnSwitchIn(0'u32, 0'u64)
  for step in 0 ..< int(MaxTasks) * 100:
    discard stepWeighted(cur, now, counts, SliceNs)
    if lastRun[cur] >= 0 and step - lastRun[cur] > maxGap:
      maxGap = step - lastRun[cur]
    lastRun[cur] = step
  for i in 0 ..< int(MaxTasks):
    if counts[i] != 100'u32:
      schedTestFail("equal-weight all-slot fair share mismatch")
  if maxGap > int(MaxTasks):
    schedTestFail("equal-weight schedule starved a slot")

  # Wake floor: a task blocked while another ran may not bank unbounded credit.
  resetSynthetic()
  schedPolicyOnSpawn(1'u32, TaskWeightDefault, 0'u64)
  schedPolicyOnBlock(1'u32)
  schedPolicyOnSwitchOut(0'u32, 10_000'u64)
  schedPolicyOnWake(1'u32, 10_000'u64)
  clearCounts(counts)
  now = 10_000'u64
  cur = 0
  schedPolicyOnSwitchIn(0'u32, now)
  let first = schedPolicyDecide(0'u32, now, SliceNs)
  if first.nextId != 0:
    schedTestFail("weighted wake floor did not preserve tie-break order")
  for _ in 0 ..< 20:
    discard stepWeighted(cur, now, counts, SliceNs)
  if counts[0] != 10'u32 or counts[1] != 10'u32:
    schedTestFail("weighted wake floor did not prevent credit banking")

  # Arithmetic stays saturated and monotonic on huge elapsed times.
  resetSynthetic()
  schedPolicyOnSpawn(1'u32, TaskWeightDefault, 0'u64)
  let huge = 0x8000000000000000'u64
  schedPolicyOnSwitchOut(0'u32, huge)
  let d = schedPolicyDecide(0'u32, huge, SliceNs)
  if d.nextId != 1:
    schedTestFail("weighted vruntime overflow wrapped or moved backwards")
  let sat = schedPolicyDecide(1'u32, 0xFFFFFFFFFFFFFFFF'u64 - 500'u64, SliceNs)
  if sat.deadlineNs != 0xFFFFFFFFFFFFFFFF'u64:
    schedTestFail("weighted deadline did not saturate")

  # Sole runnable task is re-picked with a fresh deadline.
  resetSynthetic()
  let sole = schedPolicyDecide(0'u32, 5'u64 * SliceNs, SliceNs)
  if sole.nextId != 0 or sole.deadlineNs != 6'u64 * SliceNs:
    schedTestFail("weighted same-task repick decision mismatch")

proc singleTaskWorker(arg: pointer) {.nimcall.} =
  discard arg
  while taskAuditSnapshot().preemptTicks < singleTargetTicks:
    discard
  var guard = irqLock()
  discard taskWakeAll(cast[pointer](addr singleWaiter))
  irqUnlock(guard)

proc testSameTaskRearm() =
  let before = taskAuditSnapshot()
  if timerArmedState() or timerPendingCount() != 0:
    schedTestFail("scheduler timer armed before preemption enabled")
  singleTargetTicks = before.preemptTicks + 3'u64
  if not taskEnablePreemption(SchedQuantumNs):
    schedTestFail("could not enable timer preemption")
  let worker = taskSpawn(singleTaskWorker, nil)
  if worker == 0'u32:
    schedTestFail("could not spawn same-task worker")
  var guard = irqLock()
  taskBlockCurrent(cast[pointer](addr singleWaiter))
  irqUnlock(guard)

  var spins = 0
  while taskState(worker) != tsDone:
    taskYield()
    inc spins
    if spins > MaxTestYields:
      schedTestFail("same-task worker did not finish")
  if not taskDisablePreemption():
    schedTestFail("preemption was not enabled before disable")
  let after = taskAuditSnapshot()
  if after.preemptTicks < singleTargetTicks:
    schedTestFail("same-task repick did not reach the tick target")
  if after.sched.sameTaskRepicks < before.sched.sameTaskRepicks + 3'u64:
    schedTestFail("same-task repicks were not observed")
  if after.sched.rearms <= before.sched.rearms:
    schedTestFail("same-task repick did not re-arm the timer")
  if after.sched.decisions <= before.sched.decisions:
    schedTestFail("policy decisions were not counted")
  if after.sched.decisionMaxTsc == 0'u64 or
      after.sched.switchMaxTsc == 0'u64:
    schedTestFail("policy-decision or switch cost was not recorded")
  if timerArmedState() or timerPendingCount() != 0:
    schedTestFail("scheduler timer armed after preemption disabled")

proc preemptWorker(arg: pointer) {.nimcall.} =
  let id = uint64(cast[uint64](arg))
  let hz = tscHz()
  if hz == 0'u64:
    schedTestFail("TSC rate is zero in preemption test")
  let targetTicks = (hz * SchedPreemptWorkNs) div 1_000_000_000'u64
  let start = readTsc()
  while readTsc() - start < targetTicks:
    if id == 1'u64:
      preemptProgress0 = preemptProgress0 + 1'u64
      if preemptProgress1 > 0'u64:
        preemptSawPeer0 = true
    else:
      preemptProgress1 = preemptProgress1 + 1'u64
      if preemptProgress0 > 0'u64:
        preemptSawPeer1 = true
  preemptDone = preemptDone + 1'u32

proc testPreemptionAndSelectionLock() =
  preemptProgress0 = 0'u64
  preemptProgress1 = 0'u64
  preemptSawPeer0 = false
  preemptSawPeer1 = false
  preemptDone = 0'u32
  let before = taskAuditSnapshot()
  if not taskEnablePreemption(SchedQuantumNs):
    schedTestFail("could not enable preemption for weighted workers")
  let w0 = taskSpawn(preemptWorker, cast[pointer](1'u64), 1024'u32)
  let w1 = taskSpawn(preemptWorker, cast[pointer](2'u64), 2048'u32)
  if w0 == 0'u32 or w1 == 0'u32:
    schedTestFail("could not spawn weighted preemption workers")
  var spins = 0
  while preemptDone < 2'u32:
    taskYield()
    inc spins
    if spins > MaxTestYields:
      schedTestFail("weighted preemption workers did not finish")
  if not taskDisablePreemption():
    schedTestFail("preemption was not enabled before disable")

  let after = taskAuditSnapshot()
  if after.preemptSwitches <= before.preemptSwitches:
    schedTestFail("preemption did not switch weighted workers")
  if after.sched.decisions <= before.sched.decisions or
      after.sched.rearms <= before.sched.rearms:
    schedTestFail("weighted policy decisions or re-arms were not counted")
  if preemptProgress0 == 0'u64 or preemptProgress1 == 0'u64:
    schedTestFail("weighted preemption worker made no progress")
  if not preemptSawPeer0 or not preemptSawPeer1:
    schedTestFail("weighted preemption workers did not interleave")
  if timerArmedState() or timerPendingCount() != 0:
    schedTestFail("scheduler timer armed after preemption disabled")

  let beforeRefusal = taskAuditSnapshot().sched.selectRefusals
  let other = if schedPolicyId() == spWeightedFair:
      spRoundRobin else: spWeightedFair
  if schedSelectPolicy(other):
    schedTestFail("post-start policy selection was accepted")
  if schedAuditSnapshot().selectRefusals != beforeRefusal + 1'u64:
    schedTestFail("post-start selection refusal was not counted")
  if schedPolicyId() == other:
    schedTestFail("refused selection still changed the policy")

proc runSchedSelfTest() =
  if irqsEnabled():
    schedTestFail("IF is set before scheduler policy self-test")
  if not timerInitialized():
    schedTestFail("timer is not initialized")
  if taskCurrentId() != 0'u32 or taskState(0'u32) != tsRunning:
    schedTestFail("boot task is not the running task")
  if schedPolicyId() != spWeightedFair:
    schedTestFail("default boot policy is not weighted fair")

  let policyId =
    when KatanaSchedPolicy == 0:
      spRoundRobin
    elif KatanaSchedPolicy == 1:
      spWeightedFair
    else:
      schedTestFail("bad scheduler policy variant")
  if not schedSelectPolicy(policyId):
    schedTestFail("boot-time policy selection was refused")
  if schedPolicyId() != policyId:
    schedTestFail("selected policy was not installed")

  if policyId == spRoundRobin:
    testRoundRobinPolicy()
  else:
    testWeightedFairPolicy()

  # Reset policy state from the synthetic scenarios before running real tasks.
  schedPolicyInitialize(0'u32, monotonicNsRaw())

  testSameTaskRearm()
  testPreemptionAndSelectionLock()

  reportAudit(policyId, taskAuditSnapshot().sched)
  discard serial.writeString("KATANA: SCHED OK\n")
  katanaHalt()

proc schedTestVariant*(): int =
  when KatanaSchedTest >= 0:
    KatanaSchedTest
  else:
    -1

proc runSchedTest*(which: int) =
  case which
  of 1:
    runSchedSelfTest()
  else:
    schedTestFail("bad scheduler test variant")
