## Concurrency and IPC self-test: cooperative tasks, timer preemption,
## bounded SPSC message queues, blocking/wakeup, and interrupt-safety checks.

import ./exceptions
import ./serial
import ./tasks
import ./scheduler
import ./ipc
import ./timer
import ./apic

const
  KatanaTaskTest {.intdefine.} = -1
  CoopYields = 6
  PreemptWorkNs = 40_000_000'u64
  PreemptQuantumNs = 4_000_000'u64
  IpcMessages = 16
  IpcQueueCapacity = 2'u32
  IpcKind = 0x49504331'u32
  MaxTestYields = 200_000

var
  coopSeq: array[CoopYields * 2, uint8]
  coopLen {.volatile.}: int = 0
  coopDone {.volatile.}: uint32 = 0'u32
  coopStackOk {.volatile.}: bool = true
  coopGuardOk {.volatile.}: bool = true
  coopStackAddrA {.volatile.}: uint64 = 0'u64
  coopStackAddrB {.volatile.}: uint64 = 0'u64
  quickCount {.volatile.}: uint32 = 0'u32
  preemptProgress0 {.volatile.}: uint64 = 0'u64
  preemptProgress1 {.volatile.}: uint64 = 0'u64
  preemptSawPeer0 {.volatile.}: bool = false
  preemptSawPeer1 {.volatile.}: bool = false
  preemptDone {.volatile.}: uint32 = 0'u32
  ipcQueue: MessageQueue
  ipcError {.volatile.}: bool = false
  ipcProducerDone {.volatile.}: bool = false
  ipcConsumerDone {.volatile.}: bool = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc taskTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: TASK FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc testQueueBasics() =
  var q: MessageQueue
  if initMessageQueue(q, 0'u32) or initMessageQueue(q, 3'u32) or
      initMessageQueue(q, 16'u32):
    taskTestFail("queue accepted a non-power-of-two or oversized capacity")
  var badMsg = IpcMessage(kind: 1'u32, value: 2'u64)
  var recvMsg: IpcMessage
  if mqTrySend(q, badMsg) != mqInvalid or mqTryRecv(q, recvMsg) != mqInvalid:
    taskTestFail("uninitialized queue did not report mqInvalid")
  if mqCount(q) != 0'u32:
    taskTestFail("uninitialized queue count is nonzero")

  if not initMessageQueue(q, 4'u32):
    taskTestFail("could not initialize capacity-4 queue")
  if mqTryRecv(q, recvMsg) != mqEmpty:
    taskTestFail("fresh queue was not empty")
  for i in 0 ..< 4:
    let msg = IpcMessage(kind: 0x10'u32 + uint32(i), value: uint64(i * 11 + 5))
    if mqTrySend(q, msg) != mqOk:
      taskTestFail("queue rejected a message before capacity")
  if mqCount(q) != 4'u32:
    taskTestFail("queue count mismatch at capacity")
  if mqTrySend(q, IpcMessage(kind: 99'u32, value: 99'u64)) != mqFull:
    taskTestFail("queue accepted a message past capacity")
  if mqCount(q) != 4'u32:
    taskTestFail("queue count changed after rejected send")
  for i in 0 ..< 4:
    if mqTryRecv(q, recvMsg) != mqOk:
      taskTestFail("queue receive failed before empty")
    if recvMsg.kind != 0x10'u32 + uint32(i) or
        recvMsg.value != uint64(i * 11 + 5):
      taskTestFail("queue FIFO order or payload mismatch")
    if mqCount(q) != uint32(4 - i - 1):
      taskTestFail("queue count mismatch while draining")
  if mqTryRecv(q, recvMsg) != mqEmpty:
    taskTestFail("drained queue was not empty")

  # Exercise index wrap with repeated short bursts.
  for round in 0 ..< 7:
    for i in 0 ..< 3:
      let msg = IpcMessage(
        kind: uint32(round),
        value: uint64(round * 100 + i))
      if mqTrySend(q, msg) != mqOk:
        taskTestFail("wrapped queue rejected a send before capacity")
    for i in 0 ..< 3:
      if mqTryRecv(q, recvMsg) != mqOk:
        taskTestFail("wrapped queue receive failed")
      if recvMsg.kind != uint32(round) or
          recvMsg.value != uint64(round * 100 + i):
        taskTestFail("wrapped queue order or payload mismatch")

proc coopWorker(arg: pointer) {.nimcall.} =
  let id = uint8(cast[uint64](arg))
  var markers: array[4, uint64]
  for i in 0 ..< 4:
    markers[i] = uint64(id) * 100'u64 + uint64(i)
  var stackLocal = uint64(id) * 0x1122'u64
  if id == 1'u8:
    coopStackAddrA = cast[uint64](addr stackLocal)
  else:
    coopStackAddrB = cast[uint64](addr stackLocal)
  for i in 0 ..< CoopYields:
    if markers[i mod 4] != uint64(id) * 100'u64 + uint64(i mod 4):
      coopStackOk = false
    if stackLocal != uint64(id) * 0x1122'u64:
      coopStackOk = false
    if coopLen >= len(coopSeq):
      coopStackOk = false
    else:
      coopSeq[coopLen] = id
      coopLen = coopLen + 1
    if id == 1'u8 and i == 2:
      var guard = irqLock()
      let depthBefore = irqOffDepth()
      taskYield()
      if irqOffDepth() != depthBefore or irqsEnabled():
        coopGuardOk = false
      irqUnlock(guard)
      if irqOffDepth() != 0'u32:
        coopGuardOk = false
    else:
      taskYield()
    if markers[i mod 4] != uint64(id) * 100'u64 + uint64(i mod 4):
      coopStackOk = false
  coopDone = coopDone + 1'u32

proc quickTask(arg: pointer) {.nimcall.} =
  let p = cast[ptr uint32](arg)
  p[] = p[] + 1'u32

proc preemptWorker(arg: pointer) {.nimcall.} =
  let id = uint64(cast[uint64](arg))
  let hz = tscHz()
  if hz == 0'u64:
    taskTestFail("TSC rate is zero in preemption test")
  # hz * (work nanoseconds) / 1e9 keeps the product well below 64-bit limits.
  let targetTicks = (hz * PreemptWorkNs) div 1_000_000_000'u64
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

proc ipcProducer(arg: pointer) {.nimcall.} =
  discard arg
  for i in 0 ..< IpcMessages:
    let msg = IpcMessage(kind: IpcKind, value: uint64(i) * 7'u64 + 3'u64)
    if mqSendBlocking(ipcQueue, msg) != mqOk:
      ipcError = true
      return
  ipcProducerDone = true

proc ipcConsumer(arg: pointer) {.nimcall.} =
  discard arg
  for i in 0 ..< IpcMessages:
    var msg: IpcMessage
    if mqRecvBlocking(ipcQueue, msg) != mqOk:
      ipcError = true
      return
    if msg.kind != IpcKind or msg.value != uint64(i) * 7'u64 + 3'u64:
      ipcError = true
      return
  ipcConsumerDone = true

proc yieldInIrqHandler(frame: ptr ExceptionFrame) {.nimcall.} =
  discard frame
  taskYield()
  discard apicEoi()

proc runTaskSelfTest() =
  if irqsEnabled():
    taskTestFail("IF is set before task self-test")
  if not timerInitialized():
    taskTestFail("timer is not initialized")
  if taskCurrentId() != 0'u32 or taskState(0'u32) != tsRunning:
    taskTestFail("boot task is not the running task")
  if not schedSelectPolicy(spRoundRobin):
    taskTestFail("could not select round-robin policy at boot")

  testQueueBasics()

  # Phase 1: cooperative round-robin with state and guard depth across yields.
  coopDone = 0'u32
  coopLen = 0
  coopStackOk = true
  coopGuardOk = true
  coopStackAddrA = 0'u64
  coopStackAddrB = 0'u64
  let taskA = taskSpawn(coopWorker, cast[pointer](1'u64))
  let taskB = taskSpawn(coopWorker, cast[pointer](2'u64))
  if taskA == 0'u32 or taskB == 0'u32 or taskA == taskB:
    taskTestFail("could not spawn cooperative tasks")
  var spins = 0
  while coopDone < 2'u32:
    taskYield()
    inc spins
    if spins > MaxTestYields:
      taskTestFail("cooperative tasks did not finish")
  if not coopStackOk:
    taskTestFail("task stack local state did not survive context switches")
  if not coopGuardOk:
    taskTestFail("IRQ guard depth or IF state broke across yield")
  if coopStackAddrA == 0'u64 or coopStackAddrB == 0'u64 or
      coopStackAddrA == coopStackAddrB:
    taskTestFail("cooperative tasks did not use distinct stacks")
  if coopLen != len(coopSeq):
    taskTestFail("cooperative task yield count mismatch")
  for i in 0 ..< len(coopSeq):
    let expected = uint8((i mod 2) + 1)
    if coopSeq[i] != expected:
      taskTestFail("cooperative round-robin order mismatch")
  if taskState(taskA) != tsDone or taskState(taskB) != tsDone:
    taskTestFail("completed tasks are not marked done")

  # Phase 2: spawn capacity, exit cleanup, and done-slot reuse.
  quickCount = 0'u32
  var quickIds: array[MaxTasks - 1, TaskId]
  for i in 0 ..< MaxTasks - 1:
    quickIds[i] = taskSpawn(quickTask, cast[pointer](addr quickCount))
    if quickIds[i] == 0'u32:
      taskTestFail("spawn failed before capacity")
  let beforeInvalid = taskAuditSnapshot().invalidSpawns
  if taskSpawn(quickTask, cast[pointer](addr quickCount)) != 0'u32:
    taskTestFail("spawn succeeded past capacity")
  if taskAuditSnapshot().invalidSpawns != beforeInvalid + 1'u64:
    taskTestFail("capacity refusal was not counted")
  spins = 0
  while quickCount < uint32(MaxTasks - 1):
    taskYield()
    inc spins
    if spins > MaxTestYields:
      taskTestFail("capacity tasks did not finish")
  for i in 0 ..< MaxTasks - 1:
    if taskState(quickIds[i]) != tsDone:
      taskTestFail("capacity task not marked done")
  let reused = taskSpawn(quickTask, cast[pointer](addr quickCount))
  if reused == 0'u32:
    taskTestFail("spawn could not reuse a completed task slot")
  spins = 0
  while quickCount < uint32(MaxTasks):
    taskYield()
    inc spins
    if spins > MaxTestYields:
      taskTestFail("reused task slot did not run")
  if taskState(reused) != tsDone:
    taskTestFail("reused task slot not marked done")

  # Phase 3: timer preemption of two non-yielding CPU-bound tasks.
  preemptProgress0 = 0'u64
  preemptProgress1 = 0'u64
  preemptSawPeer0 = false
  preemptSawPeer1 = false
  preemptDone = 0'u32
  let beforePreempt = taskAuditSnapshot()
  if not taskEnablePreemption(PreemptQuantumNs):
    taskTestFail("could not enable timer preemption")
  let preA = taskSpawn(preemptWorker, cast[pointer](1'u64))
  let preB = taskSpawn(preemptWorker, cast[pointer](2'u64))
  if preA == 0'u32 or preB == 0'u32:
    taskTestFail("could not spawn preemption workers")
  spins = 0
  while preemptDone < 2'u32:
    taskYield()
    inc spins
    if spins > MaxTestYields:
      taskTestFail("preemption workers did not finish")
  if not taskDisablePreemption():
    taskTestFail("timer preemption was not active at disable")
  let afterPreempt = taskAuditSnapshot()
  if afterPreempt.preemptSwitches <= beforePreempt.preemptSwitches:
    taskTestFail("timer preemption did not switch tasks")
  if afterPreempt.preemptTicks <= beforePreempt.preemptTicks:
    taskTestFail("scheduler tick callback did not run")
  if preemptProgress0 == 0'u64 or preemptProgress1 == 0'u64:
    taskTestFail("preempted task made no progress")
  if not preemptSawPeer0 or not preemptSawPeer1:
    taskTestFail("preemption workers did not observe interleaved progress")
  if taskState(preA) != tsDone or taskState(preB) != tsDone:
    taskTestFail("preemption workers not marked done")
  if timerPendingCount() != 0 or timerArmedState():
    taskTestFail("timer still armed after preemption disabled")

  # Phase 4: bounded SPSC blocking queue across two tasks.
  if not initMessageQueue(ipcQueue, IpcQueueCapacity):
    taskTestFail("could not initialize IPC queue")
  ipcError = false
  ipcProducerDone = false
  ipcConsumerDone = false
  let beforeIpc = taskAuditSnapshot()
  let prodId = taskSpawn(ipcProducer, nil)
  let consId = taskSpawn(ipcConsumer, nil)
  if prodId == 0'u32 or consId == 0'u32:
    taskTestFail("could not spawn IPC tasks")
  spins = 0
  while not ipcProducerDone or not ipcConsumerDone:
    taskYield()
    inc spins
    if spins > MaxTestYields:
      taskTestFail("IPC tasks did not finish")
  if ipcError:
    taskTestFail("IPC message order, payload, or status mismatch")
  let afterIpc = taskAuditSnapshot()
  if afterIpc.blocks <= beforeIpc.blocks or
      afterIpc.blocks - beforeIpc.blocks < 2'u64:
    taskTestFail("IPC tasks did not exercise full/empty blocking")
  if mqCount(ipcQueue) != 0'u32:
    taskTestFail("IPC queue not empty after consumer finished")
  if taskState(prodId) != tsDone or taskState(consId) != tsDone:
    taskTestFail("IPC tasks not marked done")

  # Phase 5: yield from interrupt context is refused and audited; the
  # software-yield vector cannot be claimed as an external handler.
  let beforeIrqAudit = irqAuditSnapshot()
  if registerIrqHandler(int(YieldVector), yieldInIrqHandler):
    taskTestFail("yield vector accepted an external handler")
  let afterYieldReg = irqAuditSnapshot()
  if afterYieldReg.yieldVectorRegistrations !=
      beforeIrqAudit.yieldVectorRegistrations + 1'u64:
    taskTestFail("yield-vector registration refusal was not counted")
  if not registerIrqHandler(int(SelfIpiVector), yieldInIrqHandler):
    taskTestFail("could not register self-IPI yield handler")
  let beforeYieldIrq = taskYieldInIrqCount()
  if not apicSendSelfIpi(SelfIpiVector):
    taskTestFail("could not send self-IPI for yield refusal test")
  waitForInterrupt()
  if taskYieldInIrqCount() != beforeYieldIrq + 1'u64:
    taskTestFail("yield inside IRQ handler was not refused and counted")
  if taskCurrentId() != 0'u32:
    taskTestFail("yield inside IRQ handler switched tasks")

  discard serial.writeString("KATANA: TASK OK\n")
  katanaHalt()

proc taskTestVariant*(): int =
  when KatanaTaskTest >= 0:
    KatanaTaskTest
  else:
    -1

proc runTaskTest*(which: int) =
  case which
  of 1:
    runTaskSelfTest()
  else:
    taskTestFail("bad task test variant")
