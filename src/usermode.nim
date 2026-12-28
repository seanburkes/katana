## Ring-3 support: address-space-backed user tasks, the int 0x80 syscall
## dispatcher, user fault containment, and the no-FP/SIMD policy.
##
## Raw probe layout (one 4 KiB page each inside PML4 index 1):
##   0x0000008000000000  code  (user, readable, executable, not writable)
##   0x0000008000001000  data  (user, readable, writable, NX)
##   0x0000008000002000  stack (user, readable, writable, NX; top at +0x1000)
##
## ELF processes use their own linked segments plus the fixed stack window in
## src/elf.nim. All user-memory access goes through src/uaccess.nim.
##
## No floating-point or SIMD state is owned by tasks. CR0.TS stays set so any
## ring-3 x87/SSE/AVX instruction raises #NM instead of silently corrupting
## state; the user fault hook terminates that task with a fault-tagged status.

import ./address
import ./memory
import ./paging
import ./exceptions
import ./uaccess
import ./elf
import ./tasks
import ./scheduler
import ./serial

const
  UserCodeVa* = UserAddressSpaceBase
  UserDataVa* = UserAddressSpaceBase + PageSize
  UserStackBase* = UserAddressSpaceBase + 2'u64 * PageSize
  UserStackTop* = UserStackBase + PageSize

  SysWrite* = 1'u64
  SysExit* = 2'u64
  SysYield* = 3'u64
  SysWait* = 4'u64
  SysSpawn* = 5'u64

  SysErr* = 0xFFFFFFFFFFFFFFFF'u64
  SysErrNoMem* = 0xFFFFFFFFFFFFFFF4'u64 # -12
  SysErrFault* = 0xFFFFFFFFFFFFFFF2'u64 # -14
  SysErrChild* = 0xFFFFFFFFFFFFFFF6'u64 # -10
  SysErrInval* = 0xFFFFFFFFFFFFFFEA'u64 # -22

  FaultExitTag* = 0x8000000000000000'u64
  MaxUserWriteBytes* = 4096'u64

  Cr0Ts = 1'u64 shl 3

type
  UserImage* = object
    start*: ptr uint8
    length*: uint64

  UserAudit* = object
    syscalls*: uint64
    writes*: uint64
    yields*: uint64
    exits*: uint64
    unknownSyscalls*: uint64
    badWrites*: uint64
    badUserCopies*: uint64
    spawns*: uint64
    spawnFaults*: uint64
    waitBlocks*: uint64
    waits*: uint64
    waitErrors*: uint64
    reaps*: uint64
    userFaults*: uint64
    lastFaultVector*: uint64
    lastFaultRip*: uint64
    lastFaultCr2*: uint64
    faultCounts*: array[32, uint64]

var
  katanaUserProbeStart {.importc: "katana_user_probe_start".}: uint8
  katanaUserProbeEnd {.importc: "katana_user_probe_end".}: uint8
  katanaUserSpinStart {.importc: "katana_user_spin_start".}: uint8
  katanaUserSpinEnd {.importc: "katana_user_spin_end".}: uint8
  katanaUserFaultKernelStart {.importc: "katana_user_fault_kernel_start".}: uint8
  katanaUserFaultKernelEnd {.importc: "katana_user_fault_kernel_end".}: uint8
  katanaUserFaultCodeStart {.importc: "katana_user_fault_code_start".}: uint8
  katanaUserFaultCodeEnd {.importc: "katana_user_fault_code_end".}: uint8
  katanaUserFaultUnmappedStart {.importc: "katana_user_fault_unmapped_start".}: uint8
  katanaUserFaultUnmappedEnd {.importc: "katana_user_fault_unmapped_end".}: uint8
  katanaUserFaultPrivStart {.importc: "katana_user_fault_priv_start".}: uint8
  katanaUserFaultPrivEnd {.importc: "katana_user_fault_priv_end".}: uint8
  katanaUserFaultFpStart {.importc: "katana_user_fault_fp_start".}: uint8
  katanaUserFaultFpEnd {.importc: "katana_user_fault_fp_end".}: uint8
  katanaUserBadWriteStart {.importc: "katana_user_badwrite_start".}: uint8
  katanaUserBadWriteEnd {.importc: "katana_user_badwrite_end".}: uint8

  writeBounce: array[MaxUserWriteBytes, uint8]

  userModeReady = false
  syscallCountValue {.volatile.}: uint64 = 0
  writeCountValue {.volatile.}: uint64 = 0
  yieldCountValue {.volatile.}: uint64 = 0
  exitCountValue {.volatile.}: uint64 = 0
  unknownSyscallCountValue {.volatile.}: uint64 = 0
  badWriteCountValue {.volatile.}: uint64 = 0
  badUserCopyCountValue {.volatile.}: uint64 = 0
  spawnCountValue {.volatile.}: uint64 = 0
  spawnFaultCountValue {.volatile.}: uint64 = 0
  waitBlockCountValue {.volatile.}: uint64 = 0
  waitCountValue {.volatile.}: uint64 = 0
  waitErrorCountValue {.volatile.}: uint64 = 0
  reapCountValue {.volatile.}: uint64 = 0
  userFaultCountValue {.volatile.}: uint64 = 0
  lastFaultVectorValue {.volatile.}: uint64 = 0
  lastFaultRipValue {.volatile.}: uint64 = 0
  lastFaultCr2Value {.volatile.}: uint64 = 0
  faultCountByVector {.volatile.}: array[32, uint64]

proc readCr0(): uint64 {.importc: "katana_read_cr0", cdecl.}
proc writeCr0(value: uint64) {.importc: "katana_write_cr0", cdecl.}
proc katanaReadCr2(): uint64 {.importc: "katana_read_cr2", cdecl.}

proc imageFrom(start, finish: ptr uint8): UserImage =
  UserImage(start: start, length: cast[uint64](finish) - cast[uint64](start))

proc userImageProbe*(): UserImage =
  imageFrom(addr katanaUserProbeStart, addr katanaUserProbeEnd)

proc userImageSpin*(): UserImage =
  imageFrom(addr katanaUserSpinStart, addr katanaUserSpinEnd)

proc userImageFaultKernel*(): UserImage =
  imageFrom(addr katanaUserFaultKernelStart, addr katanaUserFaultKernelEnd)

proc userImageFaultCode*(): UserImage =
  imageFrom(addr katanaUserFaultCodeStart, addr katanaUserFaultCodeEnd)

proc userImageFaultUnmapped*(): UserImage =
  imageFrom(addr katanaUserFaultUnmappedStart, addr katanaUserFaultUnmappedEnd)

proc userImageFaultPriv*(): UserImage =
  imageFrom(addr katanaUserFaultPrivStart, addr katanaUserFaultPrivEnd)

proc userImageFaultFp*(): UserImage =
  imageFrom(addr katanaUserFaultFpStart, addr katanaUserFaultFpEnd)

proc userImageBadWrite*(): UserImage =
  imageFrom(addr katanaUserBadWriteStart, addr katanaUserBadWriteEnd)

proc userModeInitialized*(): bool {.inline.} =
  userModeReady

proc userNoFpEnforced*(): bool {.inline.} =
  (readCr0() and Cr0Ts) != 0'u64

proc userAuditSnapshot*(): UserAudit =
  var guard = irqLock()
  result.syscalls = syscallCountValue
  result.writes = writeCountValue
  result.yields = yieldCountValue
  result.exits = exitCountValue
  result.unknownSyscalls = unknownSyscallCountValue
  result.badWrites = badWriteCountValue
  result.badUserCopies = badUserCopyCountValue
  result.spawns = spawnCountValue
  result.spawnFaults = spawnFaultCountValue
  result.waitBlocks = waitBlockCountValue
  result.waits = waitCountValue
  result.waitErrors = waitErrorCountValue
  result.reaps = reapCountValue
  result.userFaults = userFaultCountValue
  result.lastFaultVector = lastFaultVectorValue
  result.lastFaultRip = lastFaultRipValue
  result.lastFaultCr2 = lastFaultCr2Value
  for i in 0 ..< 32:
    result.faultCounts[i] = faultCountByVector[i]
  irqUnlock(guard)

proc copyToFrame(virt: uint64, src: ptr uint8, length: uint64) =
  let dst = cast[ptr UncheckedArray[uint8]](virt)
  let s = cast[ptr UncheckedArray[uint8]](src)
  var i = 0'u64
  while i < length:
    dst[int(i)] = s[int(i)]
    i = i + 1'u64

proc mapOwnedPage(aspace: var AddressSpace, va: uint64,
    perms: PagePerms): PagingError =
  let frame = allocFrame()
  if frame == 0'u64:
    return pgOutOfMemory
  let err = mapAddressSpacePage(aspace, va, frame, perms)
  if err != pgOk:
    discard freeFrame(frame)
    return err
  pgOk

proc mapBytesPage(aspace: var AddressSpace, va: uint64, src: ptr uint8,
    length: uint64, perms: PagePerms): PagingError =
  if length > PageSize:
    return pgInvalidSize
  let frame = allocFrame()
  if frame == 0'u64:
    return pgOutOfMemory
  var virt = 0'u64
  if not physToVirt(frame, PageSize, virt):
    discard freeFrame(frame)
    return pgBadPhysical
  if length > 0'u64:
    if src == nil:
      discard freeFrame(frame)
      return pgBadPhysical
    copyToFrame(virt, src, length)
  let err = mapAddressSpacePage(aspace, va, frame, perms)
  if err != pgOk:
    discard freeFrame(frame)
    return err
  pgOk

proc userCreateTask*(image: UserImage, data: pointer = nil,
    dataLen: uint64 = 0'u64, arg: uint64 = 0'u64,
    weight: uint32 = TaskWeightDefault): TaskId =
  ## Create an address space with code/data/stack pages and spawn a ring-3
  ## task at UserCodeVa. Returns 0 on failure without leaking the address space.
  if image.start == nil or image.length == 0'u64 or
      image.length > PageSize or dataLen > PageSize:
    return 0'u32
  if dataLen > 0'u64 and data == nil:
    return 0'u32
  var aspace: AddressSpace
  if createAddressSpace(aspace) != pgOk:
    return 0'u32
  let codePerms = PagePerms(writable: false, executable: true, user: true,
                            cache: cpWriteBack)
  let dataPerms = PagePerms(writable: true, executable: false, user: true,
                            cache: cpWriteBack)
  var err = mapBytesPage(aspace, UserCodeVa, image.start, image.length,
                         codePerms)
  if err == pgOk and dataLen > 0'u64:
    err = mapBytesPage(aspace, UserDataVa, cast[ptr uint8](data),
                       dataLen, dataPerms)
  if err == pgOk:
    err = mapOwnedPage(aspace, UserStackBase, dataPerms)
  if err != pgOk:
    discard destroyAddressSpace(aspace)
    return 0'u32
  let id = taskSpawnUser(UserCodeVa, UserStackTop, aspace, arg, weight)
  if id == 0'u32:
    discard destroyAddressSpace(aspace)
    return 0'u32
  id

proc spawnLoadedElf*(res: var ElfLoadResult, parentId: TaskId): TaskId =
  ## Move a successfully loaded address space into a new user task. On
  ## failure the address space is destroyed and 0 is returned.
  if res.error != elfOk or res.aspace.rootPhys == 0'u64:
    return 0'u32
  let id = taskSpawnUser(res.entry, res.initialRsp, res.aspace, 0'u64,
    TaskWeightDefault, parentId)
  if id == 0'u32:
    discard destroyAddressSpace(res.aspace)
    res.aspace.rootPhys = 0'u64
    return 0'u32
  res.aspace.rootPhys = 0'u64
  id

proc spawnElfKernel*(image: ptr uint8, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    outError: var ElfError, parentId: TaskId = 0'u32): TaskId =
  ## Kernel-side spawn path used by self-tests; user spawn goes through
  ## SYS_SPAWN with a user image pointer.
  var res = loadElf64Kernel(image, imageLen, args, argc)
  outError = res.error
  if res.error != elfOk:
    return 0'u32
  let id = spawnLoadedElf(res, parentId)
  if id == 0'u32:
    outError = elfOutOfMemory
  id

proc errnoForElf(err: ElfError): uint64 =
  case err
  of elfImageFault:
    SysErrFault
  of elfOutOfMemory:
    SysErrNoMem
  of elfTooManyArguments, elfArgumentTooLong, elfInvalidArgument:
    SysErrInval
  else:
    SysErrInval

proc userSyscallDispatch(frame: ptr ExceptionFrame) {.nimcall.} =
  syscallCountValue = syscallCountValue + 1'u64
  let number = frame.rax
  case number
  of SysWrite:
    let userPtr = frame.rdi
    let length = frame.rsi
    if length > MaxUserWriteBytes:
      badWriteCountValue = badWriteCountValue + 1'u64
      frame.rax = SysErrInval
      return
    if currentAddressSpaceRoot() != taskCurrentAspaceRoot():
      badWriteCountValue = badWriteCountValue + 1'u64
      frame.rax = SysErrFault
      return
    if copyFromUser(addr writeBounce[0], userPtr, length) != uaOk:
      badWriteCountValue = badWriteCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    var i = 0'u64
    while i < length:
      discard serial.writeByte(writeBounce[i])
      i = i + 1'u64
    writeCountValue = writeCountValue + 1'u64
    frame.rax = length
  of SysExit:
    exitCountValue = exitCountValue + 1'u64
    taskTerminateCurrentInTrap(frame.rdi)
  of SysYield:
    yieldCountValue = yieldCountValue + 1'u64
    frame.rax = 0'u64
    taskRequestTrapSchedule()
  of SysWait:
    let childId = frame.rdi
    let statusVa = frame.rsi
    let cur = taskCurrentId()
    if childId == 0'u64 or childId >= uint64(MaxTasks) or
        TaskId(childId) == cur or TaskId(childId) == 0'u32:
      waitErrorCountValue = waitErrorCountValue + 1'u64
      frame.rax = SysErrChild
      return
    let child = TaskId(childId)
    if taskParentId(child) != cur:
      waitErrorCountValue = waitErrorCountValue + 1'u64
      frame.rax = SysErrChild
      return
    let childState = taskState(child)
    if childState != tsDone:
      if childState == tsFree:
        waitErrorCountValue = waitErrorCountValue + 1'u64
        frame.rax = SysErrChild
        return
      # Rewind RIP to `int $0x80` so the syscall is retried after wakeup.
      frame.rip = frame.rip - 2'u64
      frame.rax = SysWait
      waitBlockCountValue = waitBlockCountValue + 1'u64
      taskBlockOnChild(child)
      return
    let childStatus = taskExitStatus(child)
    var statusCopy = childStatus
    if copyToUser(statusVa, addr statusCopy, 8'u64) != uaOk:
      waitErrorCountValue = waitErrorCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    var reapedStatus = 0'u64
    if not taskReap(child, reapedStatus):
      waitErrorCountValue = waitErrorCountValue + 1'u64
      frame.rax = SysErrChild
      return
    waitCountValue = waitCountValue + 1'u64
    reapCountValue = reapCountValue + 1'u64
    frame.rax = childId
  of SysSpawn:
    let imageVa = frame.rdi
    let imageLen = frame.rsi
    let argvVa = frame.rdx
    let argc = frame.rcx
    let cur = taskCurrentId()
    if argc > uint64(MaxElfArgc):
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var args: array[MaxElfArgc, ElfArg]
    if argc > 0'u64:
      if argvVa == 0'u64:
        spawnFaultCountValue = spawnFaultCountValue + 1'u64
        frame.rax = SysErrFault
        return
      var ptrs: array[MaxElfArgc, uint64]
      if copyFromUser(addr ptrs[0], argvVa, argc * 8'u64) != uaOk:
        spawnFaultCountValue = spawnFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        frame.rax = SysErrFault
        return
      var i = 0'u64
      while i < argc:
        let sva = ptrs[int(i)]
        if sva == 0'u64:
          spawnFaultCountValue = spawnFaultCountValue + 1'u64
          frame.rax = SysErrFault
          return
        var outLen = 0'u64
        let err = copyStringFromUser(
          cast[ptr uint8](addr args[int(i)].bytes[0]), MaxElfArgLen, sva,
          outLen)
        if err == uaFault:
          spawnFaultCountValue = spawnFaultCountValue + 1'u64
          badUserCopyCountValue = badUserCopyCountValue + 1'u64
          frame.rax = SysErrFault
          return
        if err != uaOk:
          spawnFaultCountValue = spawnFaultCountValue + 1'u64
          frame.rax = SysErrInval
          return
        args[int(i)].length = outLen
        i = i + 1'u64
    var res = loadElf64User(imageVa, imageLen,
      cast[ptr UncheckedArray[ElfArg]](addr args[0]), int(argc))
    if res.error != elfOk:
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      if res.error == elfImageFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = errnoForElf(res.error)
      return
    let pid = spawnLoadedElf(res, cur)
    if pid == 0'u32:
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      frame.rax = SysErrNoMem
      return
    spawnCountValue = spawnCountValue + 1'u64
    frame.rax = uint64(pid)
  else:
    unknownSyscallCountValue = unknownSyscallCountValue + 1'u64
    frame.rax = SysErr

proc userFaultHook(frame: ptr ExceptionFrame, vector: int) {.nimcall.} =
  let vec = if vector >= 0 and vector < 32: vector else: 31
  userFaultCountValue = userFaultCountValue + 1'u64
  faultCountByVector[vec] = faultCountByVector[vec] + 1'u64
  lastFaultVectorValue = uint64(vector)
  lastFaultRipValue = frame.rip
  if vector == 14:
    lastFaultCr2Value = katanaReadCr2()
  discard serial.writeString("USER: FAULT vec=")
  writeDec(uint32(vector))
  discard serial.writeString(" rip=")
  writeHex64(frame.rip)
  if vector == 14:
    discard serial.writeString(" cr2=")
    writeHex64(lastFaultCr2Value)
  discard serial.writeString("\n")
  taskTerminateCurrentInTrap(FaultExitTag or uint64(vector))

proc userModeInit*() =
  ## Install the syscall/fault hooks and enable the no-FP trap policy. Safe to
  ## call once during normal boot; emits no output.
  if userModeReady:
    return
  setSyscallHandler(userSyscallDispatch)
  setUserFaultHook(userFaultHook)
  writeCr0(readCr0() or Cr0Ts)
  userModeReady = true
