## Fixed-pool kernel tasks, cooperative yielding, timer preemption, and the
## unified interrupt-return context switch.
##
## Policy: kernel tasks own only general-purpose registers. The kernel is built
## with -mgeneral-regs-only and `check-elf` rejects FP/SIMD operands, so there
## is no FP/SIMD task state to save. User-mode XSAVE/FP policy is out of scope.
## Stacks are static 16 KiB BSS slots owned by a task until it exits.

import ./exceptions
import ./timer
import ./timerqueue
import ./serial
import ./scheduler
import ./paging
import ./signals

export scheduler.MaxTasks, scheduler.TaskId

const
  TaskStackSize* = 16384
  TaskInitialRflags = 0x202'u64 # IF=1, reserved bit 1 set
  MaxTasksInt = int(MaxTasks)
  StackCanaryA = 0x4B4154414E415354'u64
  StackCanaryB = 0xA55AA55A5AA55AA5'u64

type
  TaskProc* = proc(arg: pointer) {.nimcall.}
  TaskState* = enum
    tsFree,
    tsReady,
    tsRunning,
    tsBlocked,
    tsDone

  TaskAudit* = object
    spawns*: uint64
    yields*: uint64
    blocks*: uint64
    exits*: uint64
    switches*: uint64
    preemptSwitches*: uint64
    invalidSpawns*: uint64
    yieldInIrq*: uint64
    preemptTicks*: uint64
    waitBlocks*: uint64
    reaps*: uint64
    orphanReaps*: uint64
    signalsSent*: uint64
    signalsIgnored*: uint64
    signalsTerminated*: uint64
    sched*: SchedAudit

  Task = object
    state: TaskState
    savedRsp: uint64
    entry: TaskProc
    arg: pointer
    stackBase: uint64
    kernelStackTop: uint64
    isUser: bool
    aspace: AddressSpace
    irqDepth: uint32
    irqSavedFlags: uint64
    waitingOn: pointer
    waitingChild: TaskId
    parentId: TaskId
    exitStatus: uint64
    pendingSignals: uint64
    ignoredSignals: uint64

var
  tasks: array[MaxTasks, Task]
  taskStacks {.align: 16.}: array[MaxTasks, array[TaskStackSize, uint8]]
  currentTaskIdValue {.volatile.}: TaskId = 0'u32
  schedulerReady = false
  preemptEnabled {.volatile.}: bool = false
  preemptPending {.volatile.}: bool = false
  trapSchedulePending {.volatile.}: bool = false
  preemptQuantumNs {.volatile.}: uint64 = 0'u64
  preemptTickToken {.volatile.}: TimerToken = 0'u32
  spawnCountValue {.volatile.}: uint64 = 0
  yieldCountValue {.volatile.}: uint64 = 0
  blockCountValue {.volatile.}: uint64 = 0
  exitCountValue {.volatile.}: uint64 = 0
  switchCountValue {.volatile.}: uint64 = 0
  preemptSwitchCountValue {.volatile.}: uint64 = 0
  invalidSpawnCountValue {.volatile.}: uint64 = 0
  yieldInIrqCountValue {.volatile.}: uint64 = 0
  preemptTickCountValue {.volatile.}: uint64 = 0
  waitBlockCountValue {.volatile.}: uint64 = 0
  reapCountValue {.volatile.}: uint64 = 0
  orphanReapCountValue {.volatile.}: uint64 = 0
  signalSentCountValue {.volatile.}: uint64 = 0
  signalIgnoredCountValue {.volatile.}: uint64 = 0
  signalTerminateCountValue {.volatile.}: uint64 = 0

type
  TaskFsCloseProc* = proc(owner: TaskId) {.nimcall.}
  TaskFsPairProc* = proc(child, parent: TaskId) {.nimcall.}
  TaskFsInitProc* = proc(owner: TaskId): bool {.nimcall.}
  TaskFsForkProc* = proc(child, parent: TaskId): bool {.nimcall.}

var
  taskFsCloseAll: TaskFsCloseProc = nil
  taskFsInheritCwd: TaskFsPairProc = nil
  taskFsResetCwd: TaskFsCloseProc = nil
  taskFsInitFds: TaskFsInitProc = nil
  taskFsForkFds: TaskFsForkProc = nil

proc setTaskFsHooks*(closeAll: TaskFsCloseProc, inheritCwd: TaskFsPairProc,
    resetCwd: TaskFsCloseProc, initFds: TaskFsInitProc,
    forkFds: TaskFsForkProc) =
  taskFsCloseAll = closeAll
  taskFsInheritCwd = inheritCwd
  taskFsResetCwd = resetCwd
  taskFsInitFds = initFds
  taskFsForkFds = forkFds

proc hookCloseAll(owner: TaskId) {.inline.} =
  if not taskFsCloseAll.isNil:
    taskFsCloseAll(owner)

proc hookInheritCwd(child, parent: TaskId) {.inline.} =
  if not taskFsInheritCwd.isNil:
    taskFsInheritCwd(child, parent)

proc hookResetCwd(owner: TaskId) {.inline.} =
  if not taskFsResetCwd.isNil:
    taskFsResetCwd(owner)

proc hookInitFds(owner: TaskId): bool {.inline.} =
  if taskFsInitFds.isNil:
    return false
  taskFsInitFds(owner)

proc hookForkFds(child, parent: TaskId): bool {.inline.} =
  if taskFsForkFds.isNil:
    return true
  taskFsForkFds(child, parent)

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc katanaTaskTrap(): uint64 {.importc: "katana_task_trap", cdecl.}

proc taskTrapReturnHook(frame: ptr ExceptionFrame,
  vector: int): ptr ExceptionFrame {.nimcall.}

proc taskIdleReapHook() {.nimcall.}

proc taskFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: TASK FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc taskExit*() {.noreturn.}

proc katanaTaskStart(taskId: TaskId) {.exportc: "katanaTaskStart", cdecl.} =
  let id = int(taskId)
  if id <= 0 or id >= MaxTasksInt or tasks[id].state != tsRunning:
    taskFail("bootstrap entered with invalid task")
  let entry = tasks[id].entry
  let arg = tasks[id].arg
  if entry.isNil:
    taskFail("task entry is nil")
  entry(arg)
  taskExit()

proc initStackCanary(id: int) =
  let base = cast[ptr UncheckedArray[uint64]](addr taskStacks[id][0])
  base[0] = StackCanaryA
  base[1] = StackCanaryB

proc stackCanaryIntact(id: int): bool =
  if id <= 0 or id >= MaxTasksInt:
    return true
  if tasks[id].state == tsFree or tasks[id].stackBase == 0'u64:
    return true
  let base = cast[ptr UncheckedArray[uint64]](tasks[id].stackBase)
  base[0] == StackCanaryA and base[1] == StackCanaryB

proc initTaskFrame(id: int) =
  let base = cast[uint64](addr taskStacks[id][0])
  let kernelTop = base + uint64(TaskStackSize)
  let entryRsp = kernelTop - 8'u64 # rsp % 16 == 8
  cast[ptr uint64](entryRsp)[] = 0'u64
  # IRETQ in 64-bit mode also pops RSP and SS after RFLAGS.
  let frameAddr = entryRsp - uint64(sizeof(ExceptionFrame)) - 16'u64
  let frame = cast[ptr ExceptionFrame](frameAddr)
  frame[] = ExceptionFrame()
  frame.rdi = uint64(id)
  frame.rip = cast[uint64](katanaTaskStart)
  frame.cs = uint64(KernelCodeSelector)
  frame.rflags = TaskInitialRflags
  let iretTail = cast[ptr UncheckedArray[uint64]](
    frameAddr + uint64(sizeof(ExceptionFrame)))
  iretTail[0] = entryRsp
  iretTail[1] = uint64(KernelDataSelector)
  tasks[id].savedRsp = frameAddr
  tasks[id].stackBase = base
  tasks[id].kernelStackTop = kernelTop
  tasks[id].isUser = false

proc initUserTaskFrame(id: int, entry, initialRsp, arg: uint64) =
  let base = cast[uint64](addr taskStacks[id][0])
  let kernelTop = base + uint64(TaskStackSize)
  # Real CPL3 -> CPL0 trap entry pushes ss, rsp, rflags, cs, rip below the
  # normalized stub frame, so an initial user frame is exactly 176 bytes at
  # the top of the kernel stack (matching TSS.rsp0 = kernelTop).
  let frameAddr = kernelTop - uint64(sizeof(ExceptionFrame)) - 16'u64
  let frame = cast[ptr ExceptionFrame](frameAddr)
  frame[] = ExceptionFrame()
  frame.rdi = arg
  frame.rip = entry
  frame.cs = uint64(UserCodeSelectorRpl3)
  frame.rflags = TaskInitialRflags
  let iretTail = cast[ptr UncheckedArray[uint64]](
    frameAddr + uint64(sizeof(ExceptionFrame)))
  iretTail[0] = initialRsp
  iretTail[1] = uint64(UserDataSelectorRpl3)
  tasks[id].savedRsp = frameAddr
  tasks[id].stackBase = base
  tasks[id].kernelStackTop = kernelTop
  tasks[id].isUser = true

proc initForkUserTaskFrame(id: int, src: ptr ExceptionFrame) =
  let base = cast[uint64](addr taskStacks[id][0])
  let kernelTop = base + uint64(TaskStackSize)
  let frameAddr = kernelTop - uint64(sizeof(ExceptionFrame)) - 16'u64
  let frame = cast[ptr ExceptionFrame](frameAddr)
  frame[] = src[]
  frame.vector = 0'u64
  frame.errorCode = 0'u64
  frame.rax = 0'u64 # child returns 0 from SYS_FORK
  let srcTail = cast[ptr UncheckedArray[uint64]](
    cast[uint64](src) + uint64(sizeof(ExceptionFrame)))
  let dstTail = cast[ptr UncheckedArray[uint64]](
    frameAddr + uint64(sizeof(ExceptionFrame)))
  dstTail[0] = srcTail[0]
  dstTail[1] = srcTail[1]
  tasks[id].savedRsp = frameAddr
  tasks[id].stackBase = base
  tasks[id].kernelStackTop = kernelTop
  tasks[id].isUser = true

proc tasksInit*() =
  ## Initialize the scheduler with the boot context as task 0. Does not arm a
  ## timer; normal boot remains tickless until preemption is enabled.
  if schedulerReady:
    return
  for i in 0 ..< MaxTasksInt:
    tasks[i] = Task()
  tasks[0].state = tsRunning
  currentTaskIdValue = 0'u32
  preemptEnabled = false
  preemptPending = false
  trapSchedulePending = false
  preemptTickToken = 0'u32
  schedulerReady = true
  schedPolicyInitialize(0'u32, monotonicNsRaw())
  setTrapReturnHook(taskTrapReturnHook)
  setTimerIdleHook(taskIdleReapHook)

proc taskAuditSnapshot*(): TaskAudit =
  var guard = irqLock()
  result.spawns = spawnCountValue
  result.yields = yieldCountValue
  result.blocks = blockCountValue
  result.exits = exitCountValue
  result.switches = switchCountValue
  result.preemptSwitches = preemptSwitchCountValue
  result.invalidSpawns = invalidSpawnCountValue
  result.yieldInIrq = yieldInIrqCountValue
  result.preemptTicks = preemptTickCountValue
  result.waitBlocks = waitBlockCountValue
  result.reaps = reapCountValue
  result.orphanReaps = orphanReapCountValue
  result.signalsSent = signalSentCountValue
  result.signalsIgnored = signalIgnoredCountValue
  result.signalsTerminated = signalTerminateCountValue
  result.sched = schedAuditSnapshot()
  irqUnlock(guard)

proc taskCurrentId*(): TaskId {.inline.} =
  currentTaskIdValue

proc taskState*(id: TaskId): TaskState =
  if id >= TaskId(MaxTasks):
    return tsFree
  tasks[int(id)].state

proc taskCount*(): int =
  var count = 0
  for i in 0 ..< MaxTasksInt:
    if tasks[i].state != tsFree:
      inc count
  count

proc slotReusable(i: int): bool {.inline.} =
  ## Kernel tasks keep the original reusable-on-done slot behavior. User
  ## tasks become zombies (tsDone) until their parent or the boot harness
  ## reaps them with taskReap.
  tasks[i].state == tsFree or
    (tasks[i].state == tsDone and not tasks[i].isUser)

proc taskSpawn*(entry: TaskProc, arg: pointer,
    weight: uint32 = TaskWeightDefault): TaskId =
  if not schedulerReady or entry.isNil or weight == 0'u32 or
      weight > TaskWeightMax:
    invalidSpawnCountValue = invalidSpawnCountValue + 1'u64
    return 0'u32
  var guard = irqLock()
  var slot = -1
  for i in 1 ..< MaxTasksInt:
    if slotReusable(i):
      slot = i
      break
  if slot < 0:
    invalidSpawnCountValue = invalidSpawnCountValue + 1'u64
    irqUnlock(guard)
    return 0'u32
  tasks[slot] = Task()
  tasks[slot].state = tsReady
  tasks[slot].entry = entry
  tasks[slot].arg = arg
  initStackCanary(slot)
  initTaskFrame(slot)
  schedPolicyLockSelection()
  schedPolicyOnSpawn(TaskId(slot), weight, monotonicNsRaw())
  spawnCountValue = spawnCountValue + 1'u64
  irqUnlock(guard)
  TaskId(slot)

proc taskSpawnUser*(entry, initialRsp: uint64, aspace: AddressSpace,
    arg: uint64 = 0'u64, weight: uint32 = TaskWeightDefault,
    parentId: TaskId = 0'u32): TaskId =
  ## Spawn a ring-3 task whose page tables are `aspace`. Ownership of `aspace`
  ## transfers to the scheduler on success and is destroyed after the task
  ## terminates and another root is active. On failure the caller still owns it.
  if not schedulerReady or not pagingInitialized() or
      weight == 0'u32 or weight > TaskWeightMax or
      aspace.rootPhys == 0'u64 or aspace.rootPhys == pagingRootPhys() or
      not isUserVirtual(entry) or not isUserVirtual(initialRsp) or
      parentId >= TaskId(MaxTasks):
    invalidSpawnCountValue = invalidSpawnCountValue + 1'u64
    return 0'u32
  var guard = irqLock()
  var slot = -1
  for i in 1 ..< MaxTasksInt:
    if slotReusable(i):
      slot = i
      break
  if slot < 0:
    invalidSpawnCountValue = invalidSpawnCountValue + 1'u64
    irqUnlock(guard)
    return 0'u32
  if not hookInitFds(TaskId(slot)):
    invalidSpawnCountValue = invalidSpawnCountValue + 1'u64
    irqUnlock(guard)
    return 0'u32
  tasks[slot] = Task()
  tasks[slot].state = tsReady
  tasks[slot].parentId = parentId
  tasks[slot].aspace = aspace
  hookInheritCwd(TaskId(slot), parentId)
  initStackCanary(slot)
  initUserTaskFrame(slot, entry, initialRsp, arg)
  schedPolicyLockSelection()
  schedPolicyOnSpawn(TaskId(slot), weight, monotonicNsRaw())
  spawnCountValue = spawnCountValue + 1'u64
  irqUnlock(guard)
  TaskId(slot)

type
  TaskForkOutcome* = enum
    tfoOk,
    tfoInvalid,
    tfoNoSlot,
    tfoFs,
    tfoMemory

proc taskForkCurrent*(frame: ptr ExceptionFrame, outChild: var TaskId):
    TaskForkOutcome =
  ## Duplicate the current ring-3 task from a live syscall trap frame. On
  ## success the child is ready with its own kernel stack and trap frame, a
  ## COW-cloned address space, inherited cwd, and shared open-file
  ## descriptions. All failure paths leave the parent and all baselines intact.
  outChild = 0'u32
  if not schedulerReady or not irqInInterruptContext() or frame.isNil:
    return tfoInvalid
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt or tasks[cur].state != tsRunning or
      not tasks[cur].isUser or tasks[cur].aspace.rootPhys == 0'u64:
    return tfoInvalid
  if (frame.cs and 3'u64) != 3'u64 or not isUserVirtual(frame.rip):
    return tfoInvalid
  let tail = cast[ptr UncheckedArray[uint64]](
    cast[uint64](frame) + uint64(sizeof(ExceptionFrame)))
  if not isUserVirtual(tail[0]):
    return tfoInvalid

  var guard = irqLock()
  var slot = -1
  for i in 1 ..< MaxTasksInt:
    if slotReusable(i):
      slot = i
      break
  if slot < 0:
    irqUnlock(guard)
    return tfoNoSlot

  # Prepare fs state before the address-space clone: cloneAddressSpace only
  # commits parent COW markings after all allocations succeed, so a later
  # failure cannot leave the parent half-converted.
  hookInheritCwd(TaskId(slot), TaskId(cur))
  if not hookForkFds(TaskId(slot), TaskId(cur)):
    hookResetCwd(TaskId(slot))
    irqUnlock(guard)
    return tfoFs
  var childAspace: AddressSpace
  if cloneAddressSpace(tasks[cur].aspace, childAspace) != pgOk:
    hookCloseAll(TaskId(slot))
    hookResetCwd(TaskId(slot))
    irqUnlock(guard)
    return tfoMemory

  tasks[slot] = Task()
  tasks[slot].parentId = TaskId(cur)
  tasks[slot].aspace = childAspace
  tasks[slot].state = tsReady
  initStackCanary(slot)
  initForkUserTaskFrame(slot, frame)
  schedPolicyLockSelection()
  schedPolicyOnSpawn(TaskId(slot), schedPolicyWeightOf(TaskId(cur)),
    monotonicNsRaw())
  outChild = TaskId(slot)
  irqUnlock(guard)
  tfoOk

proc taskYieldInIrqCount*(): uint64 {.inline.} =
  yieldInIrqCountValue

proc taskYield*() =
  if not schedulerReady:
    return
  if irqInInterruptContext():
    yieldInIrqCountValue = yieldInIrqCountValue + 1'u64
    return
  var guard = irqLock()
  let cur = int(currentTaskIdValue)
  if tasks[cur].state != tsRunning:
    irqUnlock(guard)
    taskFail("yield from non-running task")
  yieldCountValue = yieldCountValue + 1'u64
  discard katanaTaskTrap()
  irqUnlock(guard)

proc taskBlockCurrent*(waiter: pointer) =
  ## Block the current task until taskWakeAll(waiter). Caller must hold an
  ## irqLock guard across this call; that guard is saved/restored per task and
  ## remains held when the task resumes.
  if not schedulerReady or irqInInterruptContext():
    taskFail("block outside task context")
  if irqRawDepth() == 0'u32:
    taskFail("block requires an IRQ guard")
  let cur = int(currentTaskIdValue)
  if tasks[cur].state != tsRunning:
    taskFail("block from non-running task")
  tasks[cur].state = tsBlocked
  tasks[cur].waitingOn = waiter
  blockCountValue = blockCountValue + 1'u64
  discard katanaTaskTrap()
  tasks[cur].waitingOn = nil

proc taskWakeAll*(waiter: pointer): uint64 =
  ## Wake every task blocked on waiter. Caller must hold an IRQ guard.
  if irqRawDepth() == 0'u32:
    taskFail("wake requires an IRQ guard")
  var woke = 0'u64
  let nowNs = monotonicNsRaw()
  for i in 0 ..< MaxTasksInt:
    if tasks[i].state == tsBlocked and tasks[i].waitingOn == waiter:
      tasks[i].state = tsReady
      tasks[i].waitingOn = nil
      schedPolicyOnWake(TaskId(i), nowNs)
      woke = woke + 1'u64
  woke

proc taskCurrentAspaceRoot*(): uint64 {.inline.} =
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    return 0'u64
  tasks[cur].aspace.rootPhys

proc taskReplaceCurrentAddressSpace*(newAspace: var AddressSpace): bool =
  ## Install `newAspace` as the current ring-3 task's address space and destroy
  ## the old image. Must be called from a syscall/fault trap context; the
  ## current task's kernel stack and TSS rsp0 stay unchanged. On a rejected
  ## pre-switch argument the caller still owns and must destroy `newAspace`.
  if not schedulerReady or not irqInInterruptContext():
    taskFail("address-space replace outside interrupt context")
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    taskFail("boot task cannot replace address space")
  if tasks[cur].state != tsRunning or not tasks[cur].isUser:
    taskFail("address-space replace from invalid task")
  if newAspace.rootPhys == 0'u64 or newAspace.rootPhys == pagingRootPhys():
    return false
  let oldAspace = tasks[cur].aspace
  if oldAspace.rootPhys == 0'u64 or oldAspace.rootPhys == pagingRootPhys():
    taskFail("address-space replace without old image")
  if switchAddressSpace(newAspace.rootPhys) != pgOk:
    taskFail("address-space replace switch failed")
  tasks[cur].aspace = newAspace
  newAspace.rootPhys = 0'u64
  var old = oldAspace
  if destroyAddressSpace(old) != pgOk:
    taskFail("address-space replace teardown failed")
  true

proc taskRequestTrapSchedule*() =
  ## Called by syscall/fault handlers running inside a trap frame to request a
  ## scheduler decision on that trap's return path.
  trapSchedulePending = true

proc wakeWaitersFor(child: TaskId) =
  let nowNs = monotonicNsRaw()
  for i in 1 ..< MaxTasksInt:
    if tasks[i].state == tsBlocked and tasks[i].waitingChild == child:
      tasks[i].state = tsReady
      tasks[i].waitingChild = 0'u32
      schedPolicyOnWake(TaskId(i), nowNs)

proc reparentChildrenOf(parent: TaskId) =
  for i in 1 ..< MaxTasksInt:
    if tasks[i].state != tsFree and tasks[i].parentId == parent:
      tasks[i].parentId = 0'u32

proc taskBlockOnChild*(child: TaskId) =
  ## Block the current ring-3 task inside its wait syscall until `child`
  ## reaches tsDone. The syscall handler rewinds RIP to the int 0x80 instruction
  ## so the syscall is re-executed when the waiter wakes.
  if not schedulerReady or not irqInInterruptContext():
    taskFail("wait block outside interrupt context")
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    taskFail("boot task cannot wait block")
  if tasks[cur].state != tsRunning or not tasks[cur].isUser:
    taskFail("wait block from non-user or non-running task")
  if child == 0'u32 or int(child) >= MaxTasksInt or
      child == TaskId(cur):
    taskFail("wait block on invalid child")
  tasks[cur].state = tsBlocked
  tasks[cur].waitingChild = child
  waitBlockCountValue = waitBlockCountValue + 1'u64
  trapSchedulePending = true

proc taskBlockOnChannelInTrap*(channel: pointer) =
  ## Block the current ring-3 task inside a syscall until an IRQ wakes it on
  ## `channel`. The syscall handler rewinds RIP to int 0x80 so the syscall is
  ## retried after wakeup.
  if not schedulerReady or not irqInInterruptContext():
    taskFail("channel block outside interrupt context")
  if channel.isNil:
    taskFail("channel block with nil channel")
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    taskFail("boot task cannot channel block")
  if tasks[cur].state != tsRunning or not tasks[cur].isUser:
    taskFail("channel block from non-user or non-running task")
  tasks[cur].state = tsBlocked
  tasks[cur].waitingOn = channel
  trapSchedulePending = true

proc taskWakeChannelFromIrq*(channel: pointer): uint64 =
  ## Wake tasks blocked on `channel` from an interrupt top half and request a
  ## scheduler decision on that interrupt's return path.
  if channel.isNil:
    return 0'u64
  var guard = irqLock()
  result = taskWakeAll(channel)
  irqUnlock(guard)
  if result > 0'u64:
    trapSchedulePending = true

proc taskTerminateCurrentInTrap*(status: uint64 = 0'u64) =
  ## Terminate the current ring-3 task from a syscall or user-fault handler.
  ## The trap-return hook performs the actual context switch.
  if not schedulerReady or not irqInInterruptContext():
    taskFail("trap terminate outside interrupt context")
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    taskFail("boot task cannot be terminated from a trap")
  if tasks[cur].state != tsRunning or not tasks[cur].isUser:
    taskFail("trap terminate from non-user or non-running task")
  let id = TaskId(cur)
  hookCloseAll(id)
  tasks[cur].state = tsDone
  tasks[cur].exitStatus = status
  exitCountValue = exitCountValue + 1'u64
  wakeWaitersFor(id)
  reparentChildrenOf(id)
  trapSchedulePending = true

type
  TaskSignalOutcome* = enum
    tsoInvalid,
    tsoQueued,
    tsoIgnored

proc taskSetSignalAction*(sig, action: uint64): bool =
  ## Set default/ignore action for the current ring-3 task. Only a small
  ## fixed set of signals is supported; SIGKILL cannot be ignored.
  if not signalIsSupported(sig) or sig == SignalKill:
    return false
  if action != SignalDefaultAction and action != SignalIgnoreAction:
    return false
  var guard = irqLock()
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt or not tasks[cur].isUser or
      tasks[cur].state == tsFree or tasks[cur].state == tsDone:
    irqUnlock(guard)
    return false
  let bit = signalBit(sig)
  if action == SignalIgnoreAction:
    tasks[cur].ignoredSignals = tasks[cur].ignoredSignals or bit
    tasks[cur].pendingSignals = tasks[cur].pendingSignals and not bit
  else:
    tasks[cur].ignoredSignals = tasks[cur].ignoredSignals and not bit
  irqUnlock(guard)
  true

proc taskSendSignal*(id: TaskId, sig: uint64): TaskSignalOutcome =
  ## Queue a supported signal for a live ring-3 task and wake it if blocked.
  ## Ignored signals succeed without becoming pending. SIGKILL cannot be
  ## ignored.
  if not signalIsSupported(sig):
    return tsoInvalid
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return tsoInvalid
  var guard = irqLock()
  let t = addr tasks[int(id)]
  if not t.isUser or t.state == tsFree or t.state == tsDone:
    irqUnlock(guard)
    return tsoInvalid
  let bit = signalBit(sig)
  if sig != SignalKill and (t.ignoredSignals and bit) != 0'u64:
    signalIgnoredCountValue = signalIgnoredCountValue + 1'u64
    irqUnlock(guard)
    return tsoIgnored
  t.pendingSignals = t.pendingSignals or bit
  signalSentCountValue = signalSentCountValue + 1'u64
  if t.state == tsBlocked:
    t.waitingOn = nil
    t.waitingChild = 0'u32
    t.state = tsReady
    schedPolicyOnWake(id, monotonicNsRaw())
    trapSchedulePending = true
  irqUnlock(guard)
  tsoQueued

proc taskDeliverPendingSignalInTrap*(): bool =
  ## Deliver a pending default-terminate signal for the current ring-3 task.
  ## Called at syscall entry (so retried syscalls observe the signal) and on
  ## every trap return. There are no custom user handlers in this milestone.
  if not schedulerReady or not irqInInterruptContext():
    return false
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    return false
  let t = addr tasks[cur]
  if not t.isUser or t.state != tsRunning:
    return false
  let pending = t.pendingSignals and not t.ignoredSignals
  if pending == 0'u64:
    return false
  var sig = 0'u64
  for s in 1'u64 .. SignalMax:
    if (pending and signalBit(s)) != 0'u64:
      sig = s
      break
  if sig == 0'u64:
    return false
  t.pendingSignals = 0'u64
  signalTerminateCountValue = signalTerminateCountValue + 1'u64
  taskTerminateCurrentInTrap(signalExitStatus(sig))
  true

proc taskExitStatus*(id: TaskId): uint64 =
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return 0'u64
  tasks[int(id)].exitStatus

proc taskParentId*(id: TaskId): TaskId =
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return 0'u32
  tasks[int(id)].parentId

proc taskReap*(id: TaskId, outStatus: var uint64): bool =
  ## Reclaim a finished user-task slot and return its recorded exit status.
  ## The scheduler must already have switched away from its address space.
  if not schedulerReady or id == 0'u32 or int(id) >= MaxTasksInt:
    return false
  let slot = int(id)
  if tasks[slot].state != tsDone:
    return false
  outStatus = tasks[slot].exitStatus
  hookCloseAll(id)
  hookResetCwd(id)
  tasks[slot] = Task()
  reapCountValue = reapCountValue + 1'u64
  true

proc taskReapOrphans*(): uint64 =
  ## Reap finished user tasks whose parent is the boot kernel task. Called from
  ## the idle loop and exposed for self-tests.
  if not schedulerReady:
    return 0'u64
  var guard = irqLock()
  var reaped = 0'u64
  for i in 1 ..< MaxTasksInt:
    if tasks[i].state == tsDone and tasks[i].isUser and
        tasks[i].parentId == 0'u32:
      var status = 0'u64
      if taskReap(TaskId(i), status):
        orphanReapCountValue = orphanReapCountValue + 1'u64
        reaped = reaped + 1'u64
  irqUnlock(guard)
  reaped

proc taskIdleReapHook() {.nimcall.} =
  discard taskReapOrphans()

proc taskStackCanaryIntact*(id: TaskId): bool =
  stackCanaryIntact(int(id))

proc taskAllStackCanariesIntact*(): bool =
  for i in 1 ..< MaxTasksInt:
    if not stackCanaryIntact(i):
      return false
  true

proc taskCorruptOwnCanaryForTest*() =
  let cur = int(currentTaskIdValue)
  if cur > 0 and cur < MaxTasksInt and tasks[cur].stackBase != 0'u64:
    let base = cast[ptr UncheckedArray[uint64]](tasks[cur].stackBase)
    base[0] = 0'u64

proc taskExit*() {.noreturn.} =
  if not schedulerReady or irqInInterruptContext():
    taskFail("exit outside task context")
  let cur = int(currentTaskIdValue)
  if cur <= 0:
    taskFail("boot task cannot exit")
  var guard = irqLock()
  if tasks[cur].state != tsRunning:
    irqUnlock(guard)
    taskFail("exit from non-running task")
  let id = TaskId(cur)
  hookCloseAll(id)
  tasks[cur].state = tsDone
  tasks[cur].exitStatus = 0'u64
  exitCountValue = exitCountValue + 1'u64
  wakeWaitersFor(id)
  reparentChildrenOf(id)
  discard katanaTaskTrap()
  taskFail("exited task resumed")

proc schedTickCallback(ctx: pointer) {.nimcall.} =
  # Runs inside the timer ISR before EOI. Only mark work pending; the actual
  # scheduling decision and next-deadline arming happen on the return path.
  discard ctx
  preemptTickToken = 0'u32
  preemptPending = true
  preemptTickCountValue = preemptTickCountValue + 1'u64

proc armPreemptAfterDecision(deadlineNs: uint64) =
  # Called from the trap-return path with IF clear, after the decision has been
  # recorded. Rewrites the single scheduler deadline even when the current task
  # is re-picked.
  if not preemptEnabled:
    return
  if deadlineNs == 0'u64:
    taskFail("scheduler decision produced no deadline")
  let token = preemptTickToken
  if token != 0'u32:
    if timerReschedule(token, deadlineNs):
      schedPolicyNoteRearm()
      return
    preemptTickToken = 0'u32
  let newToken = timerScheduleAt(deadlineNs, schedTickCallback, nil)
  if newToken == 0'u32:
    taskFail("could not arm scheduler timer")
  preemptTickToken = newToken
  schedPolicyNoteRearm()

proc taskEnablePreemption*(quantumNs: uint64): bool =
  if not schedulerReady or not timerInitialized() or quantumNs == 0'u64:
    return false
  var guard = irqLock()
  if preemptEnabled:
    irqUnlock(guard)
    return false
  schedPolicyLockSelection()
  preemptQuantumNs = quantumNs
  preemptPending = false
  preemptEnabled = true
  preemptTickToken = timerScheduleAfter(quantumNs, schedTickCallback, nil)
  if preemptTickToken == 0'u32:
    preemptEnabled = false
    irqUnlock(guard)
    return false
  irqUnlock(guard)
  true

proc taskDisablePreemption*(): bool =
  if not schedulerReady:
    return false
  var guard = irqLock()
  let wasEnabled = preemptEnabled
  preemptEnabled = false
  preemptPending = false
  if preemptTickToken != 0'u32:
    discard timerCancel(preemptTickToken)
    preemptTickToken = 0'u32
  irqUnlock(guard)
  wasEnabled

proc scheduleFromTrap(frame: ptr ExceptionFrame,
    preempted: bool): ptr ExceptionFrame =
  # Called from ISR return with IF clear. All task/queue state is consistent.
  let totalStart = readTsc()
  let curId = int(currentTaskIdValue)
  if not stackCanaryIntact(curId):
    taskFail("stack canary corrupt")
  if tasks[curId].state != tsRunning and tasks[curId].state != tsBlocked and
      tasks[curId].state != tsDone:
    taskFail("trap return from unexpected task state")
  let cur = addr tasks[curId]
  let nowNs = monotonicNsRaw()
  cur.savedRsp = cast[uint64](frame)
  cur.irqDepth = irqRawDepth()
  cur.irqSavedFlags = irqRawSavedFlags()
  schedPolicyOnSwitchOut(TaskId(curId), nowNs)
  if cur.state == tsRunning:
    cur.state = tsReady

  case cur.state
  of tsReady:
    discard
  of tsBlocked:
    schedPolicyOnBlock(TaskId(curId))
  of tsDone:
    schedPolicyOnDone(TaskId(curId))
  else:
    taskFail("trap return from unexpected task state")

  let quantum = if preemptEnabled: preemptQuantumNs else: 0'u64
  let decisionStart = readTsc()
  let decision = schedPolicyDecide(TaskId(curId), nowNs, quantum)
  let decisionEnd = readTsc()
  let decisionCost =
    if decisionEnd >= decisionStart: decisionEnd - decisionStart else: 0'u64
  let nextId = decision.nextId
  schedPolicyNoteDecision(nextId == curId, decisionCost)
  if nextId < 0 or nextId >= MaxTasksInt:
    taskFail("no runnable task")

  armPreemptAfterDecision(decision.deadlineNs)

  if nextId == curId:
    cur.state = tsRunning
    schedPolicyOnSwitchIn(TaskId(curId), nowNs)
    let totalEnd = readTsc()
    let totalCost = if totalEnd >= totalStart: totalEnd - totalStart else: 0'u64
    let switchCost = if totalCost >= decisionCost:
        totalCost - decisionCost else: 0'u64
    schedPolicyNoteSwitchCost(switchCost)
    return frame

  let nxt = addr tasks[nextId]
  if nxt.state != tsReady:
    taskFail("policy selected a non-ready task")
  nxt.state = tsRunning
  currentTaskIdValue = TaskId(nextId)
  schedPolicyOnSwitchIn(TaskId(nextId), nowNs)
  switchCountValue = switchCountValue + 1'u64
  if preempted:
    preemptSwitchCountValue = preemptSwitchCountValue + 1'u64
  let totalEnd = readTsc()
  let totalCost = if totalEnd >= totalStart: totalEnd - totalStart else: 0'u64
  let switchCost = if totalCost >= decisionCost:
      totalCost - decisionCost else: 0'u64
  schedPolicyNoteSwitchCost(switchCost)
  # Point the CPU at the next kernel stack for any eventual CPL3 -> CPL0
  # trap, then activate the next address space before touching its state.
  setTssRsp0(nxt.kernelStackTop)
  let nextRoot =
    if nxt.aspace.rootPhys != 0'u64: nxt.aspace.rootPhys
    else: pagingRootPhys()
  if switchAddressSpace(nextRoot) != pgOk:
    taskFail("address-space switch failed")
  let oldRoot = cur.aspace.rootPhys
  let oldDone = cur.state == tsDone
  irqSetRawState(nxt.irqDepth, nxt.irqSavedFlags)
  if oldDone and oldRoot != 0'u64:
    let destroyErr = destroyAddressSpace(cur.aspace)
    if destroyErr != pgOk:
      taskFail("address-space teardown failed")
  cast[ptr ExceptionFrame](nxt.savedRsp)

proc taskTrapReturnHook(frame: ptr ExceptionFrame,
    vector: int): ptr ExceptionFrame {.nimcall.} =
  if not schedulerReady:
    return frame
  discard taskDeliverPendingSignalInTrap()
  if trapSchedulePending:
    trapSchedulePending = false
    return scheduleFromTrap(frame, false)
  if vector == int(YieldVector):
    if irqInInterruptContext():
      yieldInIrqCountValue = yieldInIrqCountValue + 1'u64
      return frame
    return scheduleFromTrap(frame, false)
  if vector == int(TimerVector) and preemptPending:
    preemptPending = false
    if preemptEnabled:
      return scheduleFromTrap(frame, true)
  frame
