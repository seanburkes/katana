## Fixed-pool kernel tasks, cooperative yielding, timer preemption, and the
## unified interrupt-return context switch.
##
## Policy: kernel code is built with -mgeneral-regs-only and `check-elf`
## rejects FP/SIMD register operands. User tasks still own x87/SSE/AVX register
## state, so every task carries a 64-byte-aligned XSAVE-capable state image that
## is saved/restored on real switches, copied on fork, and reset on exec. Stacks
## are static 16 KiB BSS slots owned by a task until it exits.

import ./exceptions
import ./timer
import ./timerqueue
import ./serial
import ./scheduler
import ./paging
import ./signals
import ./fpu

export scheduler.MaxTasks, scheduler.TaskId

const
  TaskStackSize* = 16384
  TaskInitialRflags = 0x202'u64 # IF=1, reserved bit 1 set
  MaxTasksInt = int(MaxTasks)
  StackCanaryA = 0x4B4154414E415354'u64
  StackCanaryB = 0xA55AA55A5AA55AA5'u64

  TaskEnvMaxVars* = 8
  TaskEnvNameMax* = 24
  TaskEnvValueMax* = 64
  TaskEnvEntryMax* = TaskEnvNameMax + 1 + TaskEnvValueMax

type
  TaskProc* = proc(arg: pointer) {.nimcall.}
  TaskState* = enum
    tsFree,
    tsReady,
    tsRunning,
    tsBlocked,
    tsStopped,
    tsDone

  TaskEnvError* = enum
    teOk,
    teInvalidName,
    teInvalidValue,
    teNoEnt,
    teNoSpace,
    teTooBig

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
    signalsStopped*: uint64
    signalsContinued*: uint64
    pgrpChanges*: uint64
    sessionsCreated*: uint64
    groupSignalMembers*: uint64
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
    pgid: TaskId
    sid: TaskId
    uid: uint32
    gid: uint32
    envCount: uint8
    envLens: array[TaskEnvMaxVars, uint16]
    envData: array[TaskEnvMaxVars, array[TaskEnvEntryMax, uint8]]
    exitStatus: uint64
    stopSignal: uint64
    stopReported: bool
    pendingSignals: uint64
    ignoredSignals: uint64

var
  tasks: array[MaxTasks, Task]
  taskStacks {.align: 16.}: array[MaxTasks, array[TaskStackSize, uint8]]
  fpuStates {.align: 64.}: array[MaxTasks, array[FpuStateSize, uint8]]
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
  signalStoppedCountValue {.volatile.}: uint64 = 0
  signalContinuedCountValue {.volatile.}: uint64 = 0
  pgrpChangeCountValue {.volatile.}: uint64 = 0
  sessionCreateCountValue {.volatile.}: uint64 = 0
  groupSignalMemberCountValue {.volatile.}: uint64 = 0

type
  TaskFsCloseProc* = proc(owner: TaskId) {.nimcall.}
  TaskFsPairProc* = proc(child, parent: TaskId) {.nimcall.}
  TaskFsInitProc* = proc(owner: TaskId): bool {.nimcall.}
  TaskFsForkProc* = proc(child, parent: TaskId): bool {.nimcall.}

type
  TrapAuxProc* = proc() {.nimcall.}

var
  trapAuxProc: TrapAuxProc = nil

  taskFsCloseAll: TaskFsCloseProc = nil
  taskFsInheritCwd: TaskFsPairProc = nil
  taskFsResetCwd: TaskFsCloseProc = nil
  taskFsInitFds: TaskFsInitProc = nil
  taskFsForkFds: TaskFsForkProc = nil

proc setTrapAuxHook*(hook: TrapAuxProc) =
  trapAuxProc = hook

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

proc fpuStatePtr(id: int): pointer {.inline.} =
  addr fpuStates[id][0]

proc initTaskFpuState(id: int) =
  fpuCopyDefault(fpuStatePtr(id))

proc copyTaskFpuState(dst, src: int) =
  let d = cast[ptr UncheckedArray[uint8]](fpuStatePtr(dst))
  let s = cast[ptr UncheckedArray[uint8]](fpuStatePtr(src))
  for i in 0 ..< FpuStateSize:
    d[i] = s[i]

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
  # Keep src.errorCode: a frame forked from a fast SYSCALL entry keeps the
  # FastSyscallMarker tag so the child also returns through sysretq; legacy
  # int 0x80 frames keep 0 and return through iretq.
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
  if not fpuInitialized():
    taskFail("FPU not initialized")
  for i in 0 ..< MaxTasksInt:
    tasks[i] = Task()
    initTaskFpuState(i)
  fpuRestore(fpuStatePtr(0))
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
  result.signalsStopped = signalStoppedCountValue
  result.signalsContinued = signalContinuedCountValue
  result.pgrpChanges = pgrpChangeCountValue
  result.sessionsCreated = sessionCreateCountValue
  result.groupSignalMembers = groupSignalMemberCountValue
  result.sched = schedAuditSnapshot()
  irqUnlock(guard)

proc taskCurrentId*(): TaskId {.inline.} =
  currentTaskIdValue

proc taskUid*(id: TaskId): uint32 =
  if id >= TaskId(MaxTasks):
    return 0'u32
  tasks[int(id)].uid

proc taskGid*(id: TaskId): uint32 =
  if id >= TaskId(MaxTasks):
    return 0'u32
  tasks[int(id)].gid

proc taskSetUid*(id: TaskId, uid: uint32): bool =
  if id >= TaskId(MaxTasks):
    return false
  var guard = irqLock()
  if tasks[int(id)].state == tsFree or tasks[int(id)].state == tsDone:
    irqUnlock(guard)
    return false
  tasks[int(id)].uid = uid
  irqUnlock(guard)
  true

proc taskSetGid*(id: TaskId, gid: uint32): bool =
  if id >= TaskId(MaxTasks):
    return false
  var guard = irqLock()
  if tasks[int(id)].state == tsFree or tasks[int(id)].state == tsDone:
    irqUnlock(guard)
    return false
  tasks[int(id)].gid = gid
  irqUnlock(guard)
  true

proc taskSetCredentialsForTest*(id: TaskId, uid, gid: uint32) =
  ## Seed credentials for a non-live task slot used by kernel model tests.
  if id < TaskId(MaxTasks):
    tasks[int(id)].uid = uid
    tasks[int(id)].gid = gid

proc envNameValid(name: ptr uint8, nameLen: int): bool =
  if name.isNil or nameLen <= 0 or nameLen > TaskEnvNameMax:
    return false
  let p = cast[ptr UncheckedArray[uint8]](name)
  for i in 0 ..< nameLen:
    let c = p[i]
    let upper = c >= uint8(ord('A')) and c <= uint8(ord('Z'))
    let lower = c >= uint8(ord('a')) and c <= uint8(ord('z'))
    let digit = c >= uint8(ord('0')) and c <= uint8(ord('9'))
    if i == 0:
      if not (upper or lower or c == uint8(ord('_'))):
        return false
    elif not (upper or lower or digit or c == uint8(ord('_'))):
      return false
  true

proc findTaskEnvUnlocked(id: int, name: ptr uint8, nameLen: int): int =
  let p = cast[ptr UncheckedArray[uint8]](name)
  let count = int(tasks[id].envCount)
  for slot in 0 ..< count:
    let entryLen = int(tasks[id].envLens[slot])
    if entryLen < nameLen + 1:
      continue
    if tasks[id].envData[slot][nameLen] != uint8(ord('=')):
      continue
    var same = true
    for b in 0 ..< nameLen:
      if tasks[id].envData[slot][b] != p[b]:
        same = false
        break
    if same:
      return slot
  -1

proc copyTaskEnvUnlocked(dst, src: int) =
  tasks[dst].envCount = tasks[src].envCount
  let count = int(tasks[src].envCount)
  for slot in 0 ..< TaskEnvMaxVars:
    let n = if slot < count: int(tasks[src].envLens[slot]) else: 0
    tasks[dst].envLens[slot] = uint16(n)
    for b in 0 ..< TaskEnvEntryMax:
      tasks[dst].envData[slot][b] =
        if b < n: tasks[src].envData[slot][b] else: 0'u8

proc taskEnvCount*(id: TaskId): int =
  if id >= TaskId(MaxTasks):
    return 0
  var guard = irqLock()
  result = int(tasks[int(id)].envCount)
  irqUnlock(guard)

proc taskEnvGet*(id: TaskId, name: ptr uint8, nameLen: int, dst: ptr uint8,
    cap: uint64, outLen: var uint64): TaskEnvError =
  outLen = 0'u64
  if id >= TaskId(MaxTasks):
    return teInvalidName
  if not envNameValid(name, nameLen):
    return teInvalidName
  var guard = irqLock()
  let slot = findTaskEnvUnlocked(int(id), name, nameLen)
  if slot < 0:
    irqUnlock(guard)
    return teNoEnt
  let entryLen = int(tasks[int(id)].envLens[slot])
  let valueLen = entryLen - nameLen - 1
  if cap < uint64(valueLen + 1) or (valueLen > 0 and dst.isNil):
    irqUnlock(guard)
    return teTooBig
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for b in 0 ..< valueLen:
    d[b] = tasks[int(id)].envData[slot][nameLen + 1 + b]
  if not dst.isNil:
    d[valueLen] = 0'u8
  outLen = uint64(valueLen)
  irqUnlock(guard)
  teOk

proc taskEnvSet*(id: TaskId, name: ptr uint8, nameLen: int, value: ptr uint8,
    valueLen: int, overwrite: bool): TaskEnvError =
  if id >= TaskId(MaxTasks) or not envNameValid(name, nameLen):
    return teInvalidName
  if valueLen < 0 or valueLen > TaskEnvValueMax:
    return teInvalidValue
  if valueLen > 0 and value.isNil:
    return teInvalidValue
  let entryLen = nameLen + 1 + valueLen
  if entryLen > TaskEnvEntryMax:
    return teTooBig
  var guard = irqLock()
  let idInt = int(id)
  var slot = findTaskEnvUnlocked(idInt, name, nameLen)
  if slot >= 0 and not overwrite:
    irqUnlock(guard)
    return teOk
  if slot < 0:
    let count = int(tasks[idInt].envCount)
    if count >= TaskEnvMaxVars:
      irqUnlock(guard)
      return teNoSpace
    slot = count
    tasks[idInt].envCount = uint8(count + 1)
  for b in 0 ..< TaskEnvEntryMax:
    tasks[idInt].envData[slot][b] = 0'u8
  let np = cast[ptr UncheckedArray[uint8]](name)
  for b in 0 ..< nameLen:
    tasks[idInt].envData[slot][b] = np[b]
  tasks[idInt].envData[slot][nameLen] = uint8(ord('='))
  if valueLen > 0:
    let vp = cast[ptr UncheckedArray[uint8]](value)
    for b in 0 ..< valueLen:
      tasks[idInt].envData[slot][nameLen + 1 + b] = vp[b]
  tasks[idInt].envLens[slot] = uint16(entryLen)
  irqUnlock(guard)
  teOk

proc taskEnvUnset*(id: TaskId, name: ptr uint8, nameLen: int): TaskEnvError =
  if id >= TaskId(MaxTasks) or not envNameValid(name, nameLen):
    return teInvalidName
  var guard = irqLock()
  let idInt = int(id)
  let slot = findTaskEnvUnlocked(idInt, name, nameLen)
  if slot < 0:
    irqUnlock(guard)
    return teNoEnt
  let count = int(tasks[idInt].envCount)
  for i in slot ..< count - 1:
    tasks[idInt].envLens[i] = tasks[idInt].envLens[i + 1]
    for b in 0 ..< TaskEnvEntryMax:
      tasks[idInt].envData[i][b] = tasks[idInt].envData[i + 1][b]
  let last = count - 1
  tasks[idInt].envLens[last] = 0'u16
  for b in 0 ..< TaskEnvEntryMax:
    tasks[idInt].envData[last][b] = 0'u8
  tasks[idInt].envCount = uint8(count - 1)
  irqUnlock(guard)
  teOk

proc taskEnvEntry*(id: TaskId, index: int, dst: ptr uint8,
    cap: uint64, outLen: var uint64): TaskEnvError =
  outLen = 0'u64
  if id >= TaskId(MaxTasks):
    return teNoEnt
  var guard = irqLock()
  let count = int(tasks[int(id)].envCount)
  if index < 0 or index >= count:
    irqUnlock(guard)
    return teNoEnt
  let n = int(tasks[int(id)].envLens[index])
  if cap < uint64(n) or (n > 0 and dst.isNil):
    irqUnlock(guard)
    return teTooBig
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for b in 0 ..< n:
    d[b] = tasks[int(id)].envData[index][b]
  outLen = uint64(n)
  irqUnlock(guard)
  teOk

proc taskResetCurrentFpuState*() =
  ## Reset the current ring-3 task's FPU image and live CPU state to the
  ## default x87/SSE template (used on a successful SYS_EXEC).
  let cur = int(currentTaskIdValue)
  if cur <= 0 or cur >= MaxTasksInt:
    return
  initTaskFpuState(cur)
  fpuRestore(fpuStatePtr(cur))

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
  initTaskFpuState(slot)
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
  if parentId < TaskId(MaxTasks):
    copyTaskEnvUnlocked(slot, int(parentId))
  if parentId != 0'u32 and parentId < TaskId(MaxTasks) and
      tasks[int(parentId)].isUser:
    tasks[slot].pgid = tasks[int(parentId)].pgid
    tasks[slot].sid = tasks[int(parentId)].sid
    tasks[slot].uid = tasks[int(parentId)].uid
    tasks[slot].gid = tasks[int(parentId)].gid
  tasks[slot].aspace = aspace
  hookInheritCwd(TaskId(slot), parentId)
  initTaskFpuState(slot)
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
  tasks[slot].pgid = tasks[cur].pgid
  tasks[slot].sid = tasks[cur].sid
  tasks[slot].uid = tasks[cur].uid
  tasks[slot].gid = tasks[cur].gid
  copyTaskEnvUnlocked(slot, cur)
  tasks[slot].aspace = childAspace
  tasks[slot].state = tsReady
  fpuSave(fpuStatePtr(cur))
  copyTaskFpuState(slot, cur)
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
  ## Set default/ignore action for the current ring-3 task. SIGKILL, SIGSTOP,
  ## and SIGCONT cannot be ignored or changed.
  if not signalIsSupported(sig) or signalCannotIgnore(sig):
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
  ## Queue a supported signal for a live ring-3 task and wake it if blocked or
  ## stopped by a terminating signal. SIGCONT resumes a stopped task and
  ## clears pending stop signals; ignored signals succeed without pending.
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
  if sig == SignalCont:
    t.pendingSignals = t.pendingSignals and
      not (signalBit(SignalStop) or signalBit(SignalTstp))
    if t.state == tsStopped:
      t.state = tsReady
      t.stopSignal = 0'u64
      t.stopReported = false
      schedPolicyOnWake(id, monotonicNsRaw())
      signalContinuedCountValue = signalContinuedCountValue + 1'u64
      trapSchedulePending = true
    signalSentCountValue = signalSentCountValue + 1'u64
    irqUnlock(guard)
    return tsoQueued
  if sig != SignalKill and sig != SignalStop and
      (t.ignoredSignals and bit) != 0'u64:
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
  elif t.state == tsStopped and signalDefaultTerminates(sig):
    t.state = tsReady
    t.stopReported = false
    schedPolicyOnWake(id, monotonicNsRaw())
    trapSchedulePending = true
  irqUnlock(guard)
  tsoQueued

proc taskApplyPendingSignalInTrap*(frame: ptr ExceptionFrame,
    rewindToSyscall: bool): bool =
  ## Deliver a pending default-action signal for the current ring-3 task.
  ## Termination and stop both leave the task runnable/stopped via the
  ## scheduler decision on this trap return; stop rewinds the syscall when
  ## invoked at syscall entry so the syscall retries after SIGCONT.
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
  t.pendingSignals = t.pendingSignals and not signalBit(sig)
  if signalDefaultTerminates(sig):
    signalTerminateCountValue = signalTerminateCountValue + 1'u64
    taskTerminateCurrentInTrap(signalExitStatus(sig))
    return true
  if signalDefaultStops(sig):
    if rewindToSyscall and not frame.isNil:
      frame.rip = frame.rip - 2'u64
    t.state = tsStopped
    t.stopSignal = sig
    t.stopReported = false
    signalStoppedCountValue = signalStoppedCountValue + 1'u64
    wakeWaitersFor(TaskId(cur))
    trapSchedulePending = true
    return true
  false

proc taskPeekStoppedStatus*(id: TaskId, outStatus: var uint64): bool =
  ## Peek a child's not-yet-reported stopped status without consuming it.
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return false
  var guard = irqLock()
  let t = addr tasks[int(id)]
  if not t.isUser or t.state != tsStopped or t.stopReported:
    irqUnlock(guard)
    return false
  outStatus = WaitStoppedTag or t.stopSignal
  irqUnlock(guard)
  true

proc taskMarkStoppedReported*(id: TaskId) =
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return
  var guard = irqLock()
  if tasks[int(id)].state == tsStopped:
    tasks[int(id)].stopReported = true
  irqUnlock(guard)

type
  TaskPgidOutcome* = enum
    tpgoOk,
    tpgoNoSuch,
    tpgoPerm

  TaskGroupSignalResult* = object
    found*: bool
    queued*: uint64
    ignored*: uint64

proc taskLiveUser(id: TaskId): bool {.inline.} =
  if id == 0'u32 or int(id) >= MaxTasksInt:
    return false
  let st = tasks[int(id)].state
  tasks[int(id)].isUser and st != tsFree and st != tsDone

proc taskGetPgid*(id: TaskId, outPgid: var TaskId): bool =
  outPgid = 0'u32
  var guard = irqLock()
  if not taskLiveUser(id):
    irqUnlock(guard)
    return false
  outPgid = tasks[int(id)].pgid
  irqUnlock(guard)
  true

proc taskGetSid*(id: TaskId, outSid: var TaskId): bool =
  outSid = 0'u32
  var guard = irqLock()
  if not taskLiveUser(id):
    irqUnlock(guard)
    return false
  outSid = tasks[int(id)].sid
  irqUnlock(guard)
  true

proc taskSetPgid*(caller, target, pgid: TaskId,
    outPgid: var TaskId): TaskPgidOutcome =
  outPgid = 0'u32
  var guard = irqLock()
  if not taskLiveUser(caller):
    irqUnlock(guard)
    return tpgoNoSuch
  if not taskLiveUser(target):
    irqUnlock(guard)
    return tpgoNoSuch
  if target != caller and tasks[int(target)].parentId != caller:
    irqUnlock(guard)
    return tpgoPerm
  if tasks[int(target)].sid == target:
    irqUnlock(guard)
    return tpgoPerm
  let targetSid = tasks[int(target)].sid
  var newPgid = if pgid == 0'u32: target else: pgid
  if newPgid != target:
    var found = false
    for i in 1 ..< MaxTasksInt:
      let id = TaskId(i)
      if taskLiveUser(id) and tasks[i].sid == targetSid and
          tasks[i].pgid == newPgid:
        found = true
        break
    if not found:
      irqUnlock(guard)
      return tpgoPerm
  tasks[int(target)].pgid = newPgid
  pgrpChangeCountValue = pgrpChangeCountValue + 1'u64
  outPgid = newPgid
  irqUnlock(guard)
  tpgoOk

proc taskCreateSession*(caller: TaskId, outSid: var TaskId): bool =
  outSid = 0'u32
  var guard = irqLock()
  if not taskLiveUser(caller):
    irqUnlock(guard)
    return false
  if tasks[int(caller)].sid == caller:
    irqUnlock(guard)
    return false
  tasks[int(caller)].sid = caller
  tasks[int(caller)].pgid = caller
  sessionCreateCountValue = sessionCreateCountValue + 1'u64
  outSid = caller
  irqUnlock(guard)
  true

proc taskSendSignalToGroup*(pgid: TaskId,
    sig: uint64): TaskGroupSignalResult =
  result = TaskGroupSignalResult()
  if pgid == 0'u32 or not signalIsSupported(sig):
    return
  for i in 1 ..< MaxTasksInt:
    let id = TaskId(i)
    var live = false
    var member = false
    var guard = irqLock()
    if taskLiveUser(id) and tasks[i].pgid == pgid:
      live = true
      member = true
    irqUnlock(guard)
    if live and member:
      result.found = true
      case taskSendSignal(id, sig)
      of tsoQueued:
        result.queued = result.queued + 1'u64
        groupSignalMemberCountValue = groupSignalMemberCountValue + 1'u64
      of tsoIgnored:
        result.ignored = result.ignored + 1'u64
        groupSignalMemberCountValue = groupSignalMemberCountValue + 1'u64
      of tsoInvalid:
        discard

proc taskPgidLiveInSession*(pgid, sid: TaskId): bool =
  if pgid == 0'u32 or sid == 0'u32:
    return false
  var guard = irqLock()
  for i in 1 ..< MaxTasksInt:
    let id = TaskId(i)
    if taskLiveUser(id) and tasks[i].sid == sid and tasks[i].pgid == pgid:
      irqUnlock(guard)
      return true
  irqUnlock(guard)
  false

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
      tasks[curId].state != tsStopped and tasks[curId].state != tsDone:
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
  of tsBlocked, tsStopped:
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
  fpuSave(fpuStatePtr(curId))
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
  fpuRestore(fpuStatePtr(nextId))
  cast[ptr ExceptionFrame](nxt.savedRsp)

proc taskTrapReturnHook(frame: ptr ExceptionFrame,
    vector: int): ptr ExceptionFrame {.nimcall.} =
  if not schedulerReady:
    return frame
  if not trapAuxProc.isNil:
    trapAuxProc()
  discard taskApplyPendingSignalInTrap(frame, false)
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
